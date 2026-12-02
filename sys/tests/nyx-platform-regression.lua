local sys = ...
local rawArgs = { select(2, ...) }
local quiet = false
for _, a in ipairs(rawArgs) do
    if a == "-q" or a == "--quiet" then quiet = true end
end

local me = sys.proc.self()
local myTty = me.tty or 1
local TMP_DIR = "/tmp/_nyx_platform_regression_" .. tostring(me.pid)

local totalPass, totalFail, totalSkip = 0, 0, 0
local failedList = {}
local skippedList = {}

local function out(msg, col)
    sys.io.writeLine(tostring(msg or ""), col or "0")
end

local function check(id, cond, detail)
    if cond then
        totalPass = totalPass + 1
    else
        totalFail = totalFail + 1
        failedList[#failedList + 1] = tostring(id) .. (detail and (":" .. tostring(detail)) or "")
        out("F" .. id .. (detail and (":" .. tostring(detail)) or ""), "e")
    end
end

local function skip(id, reason)
    totalSkip = totalSkip + 1
    skippedList[#skippedList + 1] = tostring(id) .. (reason and (":" .. tostring(reason)) or "")
    if not quiet then out("S" .. id .. (reason and (":" .. tostring(reason)) or ""), "4") end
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

local function testSandboxAndSecurity()

    check(63, type(sys.version) == "string" and #sys.version > 0, sys.version)
    local monotonicA = sys.time and sys.time.monotonic and sys.time.monotonic() or nil
    local monotonicB = sys.time and sys.time.uptime and sys.time.uptime() or nil
    local clockDiagnostics = sys.time and sys.time.diagnostics and sys.time.diagnostics() or nil
    check(67,
        type(monotonicA) == "number" and type(monotonicB) == "number"
        and monotonicB >= monotonicA and type(clockDiagnostics) == "table"
        and clockDiagnostics.source == "os.clock")
    check(68,
        type(clockDiagnostics) == "table"
        and clockDiagnostics.resolutionMs == 50
        and clockDiagnostics.precision == "computer-tick",
        clockDiagnostics)
    check(71, sys.proc.hasCap(me.pid, "root") ~= true)

    check(73,
        sys.proc.hasCap(me.pid, "fs_unmount") ~= true)
    local customMountOk, customMountErr = pcall(sys.fs.mount, "/tmp/_nyx_platform_regression_mount", "test", {})
    check(76,
        customMountOk == false and tostring(customMountErr):find("root", 1, true) ~= nil,
        customMountErr)
    local coreUnmountOk, coreUnmountResult = pcall(sys.fs.unmount, "/tmp")
    local deniedByCapability = not coreUnmountOk
        and tostring(coreUnmountResult):find("missing capability 'fs_unmount'", 1, true) ~= nil
    local deniedByCoreVfs = coreUnmountOk and coreUnmountResult == false
    check(83,
        deniedByCapability or deniedByCoreVfs,
        tostring(coreUnmountResult))
    check(86, getmetatable("") == nil)
    check(87, getmetatable(123) == nil)
    check(88, getmetatable(function() end) == nil)

    local uTbl = setmetatable({}, { __index = { x = 7 } })
    check(91, type(getmetatable(uTbl)) == "table" and uTbl.x == 7)

    check(93, not pcall(function() sys.hack = 1 end))
    check(94, not pcall(rawset, sys, "hack", 1))
    check(95, not pcall(rawset, sys.keys, "hack", 1))
    check(96, not pcall(table.insert, sys.keys, 1))
    check(97, not pcall(table.remove, sys.keys, 1))
    check(98, not pcall(table.sort, sys.keys))

    local fnBin, errBin = load("\27LuaQ\0", "bin", "b")
    check(101, fnBin == nil, errBin)

    local fnTxt = load("return 2 + 3", "txt", "t")
    check(104, type(fnTxt) == "function" and fnTxt() == 5)

    local spBad, spErr = sys.proc.spawn("bad", function() end)
    check(107, spBad == nil, spErr)
    local quotaBeforeInvalidSpawn = sys.monitor.snapshot().quotas.usage.processes or 0
    local badIoPid, badIoErr = sys.proc.spawn("t_bad_io", "/bin/grep.lua", { io = true })
    local badArgsPid, badArgsErr = sys.proc.spawn("t_bad_args", "/bin/grep.lua", { args = { sys } })
    local badCapsPid, badCapsErr = sys.proc.spawn("t_bad_caps", "/bin/grep.lua", { caps = { root = true } })
    local quotaAfterInvalidSpawn = sys.monitor.snapshot().quotas.usage.processes or 0
    check(113,
        badIoPid == nil and badArgsPid == nil and badCapsPid == nil
        and quotaBeforeInvalidSpawn == quotaAfterInvalidSpawn,
        tostring(badIoErr) .. "; " .. tostring(badArgsErr) .. "; " .. tostring(badCapsErr))

    local pSleep = writeHelper("sleep_rt.lua", "local s = ...; s.proc.sleep(1.0)")
    local callerOpts = { priority = "REALTIME" }
    local pidRtStr = sys.proc.spawn("t_rt_str", pSleep, callerOpts)
    local infoStr = pidRtStr and findProc(pidRtStr) or nil
    if pidRtStr then sys.proc.kill(pidRtStr, sys.signals.SIGKILL); sys.proc.wait(pidRtStr, 1) end
    check(123,
        pidRtStr ~= nil and infoStr ~= nil and infoStr.priority == sys.priority.NORMAL,
        infoStr and ("prio=" .. tostring(infoStr.priority)) or "no proc")
    check(126, callerOpts.priority == "REALTIME" and callerOpts.ppid == nil)

    local pidRtNum = sys.proc.spawn("t_rt_num", pSleep, { priority = sys.priority.REALTIME })
    local infoNum = pidRtNum and findProc(pidRtNum) or nil
    local okSetRt = pidRtNum and sys.proc.setPriority(pidRtNum, sys.priority.REALTIME)
    local okSetIdle = pidRtNum and sys.proc.setPriority(pidRtNum, sys.priority.IDLE)
    local infoIdle = pidRtNum and findProc(pidRtNum) or nil
    if pidRtNum then sys.proc.kill(pidRtNum, sys.signals.SIGKILL); sys.proc.wait(pidRtNum, 1) end
    check(134,
        infoNum ~= nil and infoNum.priority == sys.priority.NORMAL and not okSetRt)
    check(136,
        okSetIdle == true and infoIdle ~= nil and infoIdle.priority == sys.priority.IDLE)

    local pForgeR = writeHelper("forge_r.lua", 'coroutine.yield("__pipe__", {})')
    local pidFR = sys.proc.spawn("t_forge_r", pForgeR)
    local okFR, codeFR, errFR = sys.proc.wait(pidFR, 2)
    check(142, okFR == false and codeFR == 1 and tostring(errFR):find("forged") ~= nil, errFR)

    local pForgeW = writeHelper("forge_w.lua", 'coroutine.yield("__pipe_write__", {})')
    local pidFW = sys.proc.spawn("t_forge_w", pForgeW)
    local okFW, codeFW, errFW = sys.proc.wait(pidFW, 2)
    check(147, okFW == false and codeFW == 1 and tostring(errFW):find("forged") ~= nil, errFW)

    local pBadY = writeHelper("bad_yield.lua", "coroutine.yield(12345)")
    local pidBY = sys.proc.spawn("t_bady", pBadY)
    local okBY, _, errBY = sys.proc.wait(pidBY, 2)
    check(152, okBY == false and tostring(errBY):find("Invalid yield") ~= nil, errBY)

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
    check(168,
        mPr ~= nil and okPr == true and codePr == 0, "ok=" .. tostring(okPr) .. " code=" .. tostring(codePr))

    local probeDeviceName = ""
    local probeDevicesOk, probeDevices = pcall(sys.hal.list)
    if probeDevicesOk and type(probeDevices) == "table" and type(probeDevices[1]) == "table" then
        probeDeviceName = tostring(probeDevices[1].name or "")
    end
    local pCaps = writeHelper("caps_check.lua", [[
        local s, deviceName = ...
        local failures = {}
        local function mustDeny(label, fn)
            local ok, r1, r2 = pcall(fn)
            if ok and r1 ~= false and r1 ~= nil then
                failures[#failures + 1] = label
            end
        end
        local function mustRequireCap(label, cap, fn)
            local ok, err = pcall(fn)
            local expected = not ok and tostring(err):find(
                "missing capability '" .. cap .. "'", 1, true) ~= nil
            if not expected then failures[#failures + 1] = label end
        end
        mustDeny("power.reboot", function() return s.power.reboot() end)
        mustDeny("power.shutdown", function() return s.power.shutdown() end)
        mustDeny("hal.term", function() return s.hal.term() end)
        mustDeny("hal.turtle", function() return s.hal.turtle() end)
        mustDeny("hal.redstone", function() return s.hal.redstone() end)
        mustDeny("hal.http", function() return s.hal.http() end)
        mustRequireCap("hal.profile", "monitor_read", function() return s.hal.profile() end)
        mustRequireCap("hal.list", "monitor_read", function() return s.hal.list() end)
        mustRequireCap("hal.inspect", "monitor_read", function() return s.hal.inspect(deviceName) end)
        mustRequireCap("hal.owner", "monitor_read", function() return s.hal.owner(deviceName) end)
        mustRequireCap("hal.diagnose", "hw_diag", function() return s.hal.diagnose("unknown") end)
        mustDeny("lib.reload", function() return s.lib.reload("fmt") end)
        mustDeny("fs.mount", function() return s.fs.mount("/tmp/m", "x", {}) end)
        mustDeny("fs.unmount", function() return s.fs.unmount("/tmp") end)
        local okCap1, errCap1 = s.proc.hasCap(1, "root")
        if okCap1 ~= false then failures[#failures + 1] = "hasCap(1)" end
        if type(deviceName) == "string" and deviceName ~= "" then
            local okCall = s.hal.call(deviceName, "noSuchMethod")
            if okCall ~= false then failures[#failures + 1] = "hal.call" end
            local okClaim = s.hal.claim(deviceName)
            if okClaim ~= false then failures[#failures + 1] = "hal.claim" end
        end
        if #failures > 0 then
            s.io.writeLine(table.concat(failures, ","))
            s.proc.exit(1)
        end
        s.proc.exit(0)
    ]])
    local rC, wC = sys.io.pipe()
    local pidC = sys.proc.spawn("t_caps", pCaps, {
        args = { probeDeviceName }, caps = {}, io = { stdout = wC, stderr = wC }
    })
    wC.close()
    local outC = rC.readAll()
    rC.close()
    local okC, codeC = sys.proc.wait(pidC, 2)
    check(211,
        okC == true and codeC == 0, outC)
end

local function testProcessesAndSignals()

    local pArgs = writeHelper("args_exit.lua", [[
        local s, a, b = ...
        if a == "hello" and b == "42" then s.proc.exit(42) end
        s.proc.exit(99)
    ]])
    local pidA = sys.proc.spawn("t_args", pArgs, { args = { "hello", "42" } })
    local okA, codeA = sys.proc.wait(pidA, 2)
    check(224, okA == false and codeA == 42, "code=" .. tostring(codeA))

    local pErr = writeHelper("crash_child.lua", 'error("BOOM_TEST")')
    local pidE = sys.proc.spawn("t_err", pErr)
    local okE, codeE, errE = sys.proc.wait(pidE, 2)
    check(229,
        okE == false and codeE == 1 and tostring(errE):find("BOOM_TEST") ~= nil, errE)

    local pLong = writeHelper("long_sleep.lua", "local s = ...; s.proc.sleep(5)")
    local pidL = sys.proc.spawn("t_long", pLong)
    local okW, codeW, errW = sys.proc.wait(pidL, 0.05)
    check(235, okW == nil and errW == "timeout", errW)
    sys.proc.kill(pidL, sys.signals.SIGKILL)
    local okL2, codeL2 = sys.proc.wait(pidL, 2)
    check(238, okL2 == false and codeL2 == 137, codeL2)

    local okP1K = sys.proc.signal(1, sys.signals.SIGKILL)
    local okP1S = sys.proc.signal(1, sys.signals.SIGSTOP)
    local okP1T = sys.proc.signal(1, sys.signals.SIGTERM)
    check(243,
        okP1K == false and okP1S == false and okP1T == false)
    check(245,
        sys.proc.trap(sys.signals.SIGKILL, true) == false and sys.proc.trap(sys.signals.SIGSTOP, true) == false)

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
    check(267, okTr == true and codeTr == 0, codeTr)

    local pidUt = sys.proc.spawn("t_untrap", pLong)
    sys.proc.signal(pidUt, sys.signals.SIGTERM)
    local okUt, codeUt = sys.proc.wait(pidUt, 2)
    check(272, okUt == false and codeUt == 143, codeUt)

    local leakFileK = TMP_DIR .. "/self_kill_leak"
    local pSK = writeHelper("self_kill.lua", [[
        local s, marker = ...
        s.proc.kill(s.proc.self().pid, s.signals.SIGKILL)
        local f = s.fs.open(marker, "w")
        if f then f.write("LEAK"); f.close() end
    ]])
    local pidSK = sys.proc.spawn("t_sk", pSK, { args = { leakFileK } })
    local okSK, codeSK = sys.proc.wait(pidSK, 2)
    check(283,
        okSK == false and codeSK == 137 and not sys.fs.exists(leakFileK),
        "code=" .. tostring(codeSK) .. " leak=" .. tostring(sys.fs.exists(leakFileK)))

    local leakFileT = TMP_DIR .. "/self_term_leak"
    local pST = writeHelper("self_term.lua", [[
        local s, marker = ...
        s.proc.signal(s.proc.self().pid, s.signals.SIGTERM)
        local f = s.fs.open(marker, "w")
        if f then f.write("LEAK"); f.close() end
    ]])
    local pidST = sys.proc.spawn("t_st", pST, { args = { leakFileT } })
    local okST, codeST = sys.proc.wait(pidST, 2)
    check(296,
        okST == false and codeST == 143 and not sys.fs.exists(leakFileT),
        "code=" .. tostring(codeST) .. " leak=" .. tostring(sys.fs.exists(leakFileT)))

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
    check(314,
        becameStopped and okSS == true and codeSS == 0 and msgSS ~= nil and msgSS.payload == "OK",
        "stopped=" .. tostring(becameStopped) .. " ok=" .. tostring(okSS))

    local pTmr = writeHelper("stop_timer.lua", [[
        local s = ...
        s.ipc.send(s.proc.self().ppid, "tmr_start", true)
        s.proc.sleep(0.1)
        s.proc.exit(0)
    ]])
    local pidTm = sys.proc.spawn("t_tmr", pTmr)
    local mTm = sys.ipc.recv(2, "tmr_start")
    sys.proc.sleep(0.05) 
    sys.proc.signal(pidTm, sys.signals.SIGSTOP)
    sys.proc.sleep(0.25) 
    sys.proc.signal(pidTm, sys.signals.SIGCONT)
    local okTm, codeTm = sys.proc.wait(pidTm, 2)
    check(331,
        mTm ~= nil and okTm == true and codeTm == 0, "ok=" .. tostring(okTm) .. " code=" .. tostring(codeTm))
end

local function testIpcAndRegistry()

    local reserved = { "proc.exit", "proc.signal", "hal.attached", "hal.detached",
        "hal.claimed", "hal.released", "registry.registered", "__rpc_req__", "__rpc_res__", "__forged__" }
    local allBlocked = true
    for _, t in ipairs(reserved) do
        local okS = sys.ipc.send(me.pid, t, {})
        local cntP = sys.ipc.publish(t, {})
        if okS ~= false or cntP ~= 0 then allBlocked = false end
    end
    check(345, allBlocked)

    sys.ipc.send(me.pid, "st_a", 1)
    sys.ipc.send(me.pid, "st_b", 2)
    local mb = sys.ipc.recv(1, "st_b")
    local ma = sys.ipc.poll("st_a")
    check(351,
        mb ~= nil and mb.payload == 2 and ma ~= nil and ma.payload == 1)

    sys.ipc.subscribe("st_pubsub")
    local pubCnt = sys.ipc.publish("st_pubsub", "ping")
    local mPub = sys.ipc.poll("st_pubsub")
    sys.ipc.unsubscribe("st_pubsub")
    check(358, pubCnt >= 1 and mPub ~= nil and mPub.payload == "ping")

    local svcName = "_st_rpc_" .. tostring(me.pid)
    local pRpc = writeHelper("rpc_srv.lua", [[
        local s, name = ...
        local okReg = s.registry.registerRPC(name, { "double" })
        s.ipc.send(s.proc.self().ppid, "rpc_up", okReg)
        if okReg then
            local req = s.ipc.recv(3, "__rpc_req__")
            if req and req.payload and req.payload.method == "double" then
                s.ipc.reply(req, true, (req.payload.data or 0) * 2)
            end
        end
        s.ipc.recv(3, "rpc_quit")
        s.proc.exit(0)
    ]])
    local pidRpc = sys.proc.spawn("t_rpc", pRpc, { args = { svcName } })
    local mUp = sys.ipc.recv(2, "rpc_up")
    local rpcDescription = sys.registry.describe(svcName)
    local rpcApi = sys.registry.get(svcName)
    local hijackOk = sys.registry.register(svcName, { evil = true })
    local okCall, resCall = sys.ipc.call(svcName, "double", 21, 2)
    local okSpoof = sys.ipc.reply({ from = me.pid, payload = { id = 999999 } }, true, "fake")

    local sharedName = "_st_shared_" .. tostring(me.pid)
    local sharedRegistered = sys.registry.register(sharedName, {
        meta = { ver = 1 },
    })
    local sharedDescription = sys.registry.describe(sharedName)
    local sharedApi = sys.registry.get(sharedName)
    local frozenOk = sharedApi ~= nil
        and not pcall(function() sharedApi.meta.ver = 99 end)
    local sharedCallOK, sharedCallErr = sys.ipc.call(sharedName, "double", 21, 1)
    local sharedRemoved = sys.registry.unregister(sharedName)

    sys.ipc.send(pidRpc, "rpc_quit", true)
    sys.proc.wait(pidRpc, 2)
    local cleaned = (sys.registry.get(svcName) == nil)

    check(383,
        mUp ~= nil and mUp.payload == true
        and type(rpcDescription) == "table" and rpcDescription.mode == "rpc"
        and type(rpcApi) == "table" and rpcApi.rpc == true
        and rpcApi.methods[1] == "double"
        and frozenOk and sharedRegistered == true
        and type(sharedDescription) == "table"
        and sharedDescription.mode == "shared"
        and sharedCallOK == false
        and tostring(sharedCallErr):find("shared API", 1, true) ~= nil
        and hijackOk == false)
    local ttyOwnerBefore, ttyIdentityBefore = sys.registry.owner("tty")
    local ttySquat = sys.registry.register("tty", { fake = true })
    local ttyOwnerAfter, ttyIdentityAfter = sys.registry.owner("tty")
    local supervisorSquat = sys.registry.register("supervisor", { fake = true })
    local reserveUnprivilegedOk = pcall(sys.registry.reserve, "_st_forbidden_reservation", "nyx-platform-regression")
    check(390,
        type(ttyOwnerBefore) == "number" and ttyIdentityBefore == "tty"
        and ttySquat == false and ttyOwnerAfter == ttyOwnerBefore
        and ttyIdentityAfter == ttyIdentityBefore and supervisorSquat == false
        and reserveUnprivilegedOk == false)
    check(395,
        okCall == true and resCall == 42 and okSpoof == false and cleaned
        and sharedCallOK == false
        and tostring(sharedCallErr):find("shared API", 1, true) ~= nil
        and sharedRemoved == true,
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
    check(411,
        badRegistryName == false and tostring(badRegistryNameErr):find("64 bytes", 1, true) ~= nil
        and badRegistryChars == false and missingRegistryApi == false)
    check(414,
        hostileRegistryOk == false and not hostilePairsCalled)

    local registryPrefix = "_st_regq_" .. tostring(me.pid) .. "_"
    local registryQuotaLimit = sys.proc.quotaStats().limits.registry_entries or 0
    if registryQuotaLimit < 1 then
        skip(420, "effective per-process registry quota is disabled")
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
            check(461,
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
            check(472, registryClean)
        end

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
    check(488, okSup == true and hasTtySvc)
    check(489, ttyHealthFields)

    local pSupDeny = writeHelper("sup_deny.lua", [[
        local s = ...
        local ok, res = s.ipc.call("supervisor", "stop", "tty", 2)
        s.proc.exit((ok == false and tostring(res):find("Permission denied") ~= nil) and 0 or 1)
    ]])
    local pidSD = sys.proc.spawn("t_sup_deny", pSupDeny, { caps = {} })
    local okSD, codeSD = sys.proc.wait(pidSD, 2)
    check(498, okSD == true and codeSD == 0, codeSD)
end

local function testLocks()

    local lk1 = "_st_lk1_" .. tostring(me.pid)
    check(504,
        sys.lock.acquire(lk1) == true and sys.lock.acquire(lk1) == false)
    local overlongLockOk, overlongLockErr = sys.lock.acquire(string.rep("x", 65))
    check(507,
        overlongLockOk == false and tostring(overlongLockErr):find("64 bytes", 1, true) ~= nil
        and select(1, sys.lock.acquire("bad\nlock")) == false)

    local lkQuotaPrefix = "_st_lq_" .. tostring(me.pid) .. "_"
    local lockQuotaLimit = sys.proc.quotaStats().limits.locks or 0
    if lockQuotaLimit < 1 then
        skip(514, "effective per-process lock quota is disabled")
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
        check(553,
            okLkQuota == true and codeLkQuota == 0,
            "wait=" .. tostring(okLkQuota) .. " code=" .. tostring(codeLkQuota))
    end

    local pLkTo = writeHelper("lk_to.lua", [[
        local s, name = ...
        local ok, err = s.lock.acquire(name, 0.05)
        s.proc.exit((ok == false and err == "timeout") and 0 or 1)
    ]])
    local pidLT = sys.proc.spawn("t_lk_to", pLkTo, { args = { lk1 } })
    local okLT, codeLT = sys.proc.wait(pidLT, 2)
    check(565, okLT == true and codeLT == 0)
    check(566, sys.lock.release(lk1) == true)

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
    check(584,
        okLkTimeoutQuota == true and codeLkTimeoutQuota == 0)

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
    check(600, gotAfterKill == true)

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
    sys.proc.sleep(0.05) 
    sys.proc.signal(pidLA, sys.signals.SIGSTOP)

    local pidLB = sys.proc.spawn("t_lk_b", pLkWait, { args = { lk3, "B" } })
    sys.ipc.recv(2, "lk_w_B")
    sys.proc.sleep(0.05) 

    sys.lock.release(lk3) 
    local okLB, codeLB = sys.proc.wait(pidLB, 2)
    local mGotB = sys.ipc.poll("lk_got_B")

    sys.proc.signal(pidLA, sys.signals.SIGCONT)
    local okLA, codeLA = sys.proc.wait(pidLA, 2)
    local mGotA = sys.ipc.poll("lk_got_A")

    check(630,
        okLB == true and codeLB == 0 and mGotB ~= nil and okLA == true and codeLA == 0 and mGotA ~= nil,
        "B=" .. tostring(okLB) .. " A=" .. tostring(okLA))
end

local function testPipes()

    local r1, w1 = sys.io.pipe()
    local toLine, toErr = r1.readLine(0.05)
    check(639, toLine == nil and toErr == "timeout", toErr)
    w1.write("alpha\r\nbeta\nlast")
    w1.close()
    local l1, l2, l3, l4 = r1.readLine(), r1.readLine(), r1.readLine(), r1.readLine()
    r1.close()
    check(644,
        l1 == "alpha" and l2 == "beta" and l3 == "last" and l4 == nil)

    local rawReader, rawWriter = sys.io.pipe()
    local rawProbe = "\0A\r\nB\255C"
    local rawZeroWhileOpen = rawReader.read(0)
    local rawWriteOK, rawWriteErr = rawWriter.write(rawProbe)
    local rawZeroWithData = rawReader.read(0)
    rawWriter.close()
    local rawPartA = rawReader.read(3)
    local rawPartB = rawReader.read(2)
    local rawPartC = rawReader.read()
    local rawPartD = rawReader.read(1)
    local rawEOF = rawReader.read(1)
    local rawZeroAtEOF = rawReader.read(0)
    local fractionalCountOK = pcall(rawReader.read, 1.5)
    rawReader.close()
    check(1520,
        rawZeroWhileOpen == "" and rawZeroWithData == "" and rawWriteOK == true
        and rawPartA == "\0A\r" and rawPartB == "\nB"
        and rawPartC == "\255" and rawPartD == "C"
        and rawEOF == nil and rawZeroAtEOF == nil and not fractionalCountOK,
        tostring(rawWriteErr))

    local pReadOnlyStdin = writeHelper("pipe_read_only_stdin.lua", [[
        local s = ...
        local first = s.io.read(1)
        local second = s.io.read(1)
        s.proc.exit(first == "R" and second == nil and 0 or 1)
    ]])
    local rawInputAvailable = true
    local readOnlyInput = {
        read = function(count)
            if count ~= 1 then error("unexpected read size") end
            if rawInputAvailable then
                rawInputAvailable = false
                return "R"
            end
            return nil
        end,
    }
    local pidReadOnlyStdin, readOnlyStdinErr = sys.proc.spawn("t_pipe_read_only_stdin",
        pReadOnlyStdin, { io = { stdin = readOnlyInput } })
    local readOnlyStdinOK, readOnlyStdinCode = nil, nil
    if pidReadOnlyStdin then
        readOnlyStdinOK, readOnlyStdinCode = sys.proc.wait(pidReadOnlyStdin, 2)
    end
    check(1521,
        pidReadOnlyStdin ~= nil and readOnlyStdinOK == true and readOnlyStdinCode == 0,
        tostring(readOnlyStdinErr or readOnlyStdinCode))

    local pReadOnlyReadAll = writeHelper("pipe_read_only_readall.lua", [[
        local s = ...
        local contents = s.io.readAll()
        s.proc.exit(contents == "read-all" and 0 or 1)
    ]])
    local readAllInputPos = 1
    local readAllInput = {
        read = function(count)
            if count ~= 8192 then error("unexpected readAll chunk size") end
            if readAllInputPos > 8 then return nil end
            local chunk = ("read-all"):sub(readAllInputPos, readAllInputPos + count - 1)
            readAllInputPos = readAllInputPos + #chunk
            return chunk
        end,
    }
    local pidReadOnlyReadAll, readOnlyReadAllErr = sys.proc.spawn("t_pipe_read_only_readall",
        pReadOnlyReadAll, { io = { stdin = readAllInput } })
    local readOnlyReadAllOK, readOnlyReadAllCode = nil, nil
    if pidReadOnlyReadAll then
        readOnlyReadAllOK, readOnlyReadAllCode = sys.proc.wait(pidReadOnlyReadAll, 2)
    end
    check(1522,
        pidReadOnlyReadAll ~= nil and readOnlyReadAllOK == true and readOnlyReadAllCode == 0,
        tostring(readOnlyReadAllErr or readOnlyReadAllCode))

    local boundedExactPath = writeHelper("pipe_read_only_readall_bounded.lua", [[
        local s = ...
        local contents, err = s.io.readAll(8)
        s.proc.exit(contents == "read-all" and err == nil and 0 or 1)
    ]])
    local boundedExactSource, boundedExactPos = "read-all", 1
    local boundedExactRequests = {}
    local boundedExactInput = {
        read = function(count)
            if type(count) ~= "number" or count < 1 or count > 9 then
                error("bounded readAll requested an invalid chunk size")
            end
            boundedExactRequests[#boundedExactRequests + 1] = count
            if boundedExactPos > #boundedExactSource then return nil end
            local chunk = boundedExactSource:sub(boundedExactPos, boundedExactPos + count - 1)
            boundedExactPos = boundedExactPos + #chunk
            return chunk
        end,
    }
    local boundedExactPid, boundedExactSpawnErr = sys.proc.spawn("t_pipe_readall_bounded_exact",
        boundedExactPath, { io = { stdin = boundedExactInput } })
    local boundedExactOK, boundedExactCode = nil, nil
    if boundedExactPid then boundedExactOK, boundedExactCode = sys.proc.wait(boundedExactPid, 2) end
    check(1637,
        boundedExactPid ~= nil and boundedExactOK == true and boundedExactCode == 0
        and #boundedExactRequests == 2
        and boundedExactRequests[1] == 9 and boundedExactRequests[2] == 1,
        tostring(boundedExactSpawnErr or boundedExactCode or table.concat(boundedExactRequests, ",")))

    local boundedPipePath = writeHelper("pipe_readall_bounded_kernel_pipe.lua", [[
        local s = ...
        local contents, err = s.io.readAll(5)
        local nextByte = s.io.read(1)
        s.proc.exit(contents == nil and err == "readAll limit exceeded"
            and nextByte == "5" and 0 or 1)
    ]])
    local boundedPipeReader, boundedPipeWriter = sys.io.pipe()
    boundedPipeWriter.write("0123456789")
    boundedPipeWriter.close()
    local boundedPipePid, boundedPipeSpawnErr = sys.proc.spawn("t_pipe_readall_kernel_pipe",
        boundedPipePath, { io = { stdin = boundedPipeReader } })
    local boundedPipeOK, boundedPipeCode = nil, nil
    if boundedPipePid then
        boundedPipeOK, boundedPipeCode = sys.proc.wait(boundedPipePid, 2)
    end
    boundedPipeReader.close()
    check(1638,
        boundedPipePid ~= nil and boundedPipeOK == true and boundedPipeCode == 0,
        tostring(boundedPipeSpawnErr or boundedPipeCode))

    local boundedOverflowPath = writeHelper("pipe_read_only_readall_overflow.lua", [[
        local s = ...
        local contents, err = s.io.readAll(8)
        s.proc.exit(contents == nil and err == "readAll limit exceeded" and 0 or 1)
    ]])
    local boundedOverflowSource, boundedOverflowPos = "read-all!", 1
    local boundedOverflowInput = {
        read = function(count)
            if type(count) ~= "number" or count < 1 or count > 9 then
                error("bounded readAll requested an unexpected chunk size")
            end
            if boundedOverflowPos > #boundedOverflowSource then return nil end
            local chunk = boundedOverflowSource:sub(boundedOverflowPos, boundedOverflowPos + count - 1)
            boundedOverflowPos = boundedOverflowPos + #chunk
            return chunk
        end,
    }
    local boundedOverflowPid, boundedOverflowSpawnErr = sys.proc.spawn("t_pipe_readall_bounded_overflow",
        boundedOverflowPath, { io = { stdin = boundedOverflowInput } })
    local boundedOverflowOK, boundedOverflowCode = nil, nil
    if boundedOverflowPid then boundedOverflowOK, boundedOverflowCode = sys.proc.wait(boundedOverflowPid, 2) end
    check(1639,
        boundedOverflowPid ~= nil and boundedOverflowOK == true and boundedOverflowCode == 0,
        tostring(boundedOverflowSpawnErr or boundedOverflowCode))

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
    check(659, hitCap)

    local pWriter = writeHelper("pipe_w.lua", [[
        local s = ...
        local payload = string.rep("0123456789", 7) 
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
    check(692,
        okW == true and codeW == 0 and okR == true and codeR == 0
        and mBp ~= nil and mBp.payload.count == 1200 and mBp.payload.bytes > 65536 and not mBp.payload.bad,
        mBp and ("lines=" .. tostring(mBp.payload.count) .. " bytes=" .. tostring(mBp.payload.bytes)) or "no result")

    local builtinPipelineLines = {}
    for i = 1, 1400 do
        builtinPipelineLines[i] = string.format("%04d:%s needle\n", i, string.rep("x", 72))
    end
    local builtinPipelineExpected = table.concat(builtinPipelineLines)
    local builtinPipelinePath = TMP_DIR .. "/builtin_pipeline_large.txt"
    local fixtureOpenOK, builtinPipelineFile, builtinPipelineOpenErr =
        pcall(sys.fs.open, builtinPipelinePath, "w")
    local builtinPipelineFileOK = fixtureOpenOK and builtinPipelineFile ~= nil
    if builtinPipelineFileOK then
        local writeOK, writeErr = pcall(builtinPipelineFile.write, builtinPipelineExpected)
        local closeOK, closeErr = pcall(builtinPipelineFile.close)
        builtinPipelineFileOK = writeOK and closeOK and closeErr ~= false
        if not writeOK then builtinPipelineOpenErr = writeErr end
        if not closeOK or closeErr == false then builtinPipelineOpenErr = closeErr end
    end

    local function closeTestHandle(handle)
        if handle then pcall(function()
            local close = handle.close
            if type(close) == "function" then close() end
        end) end
    end

    local function allocateTestPipe()
        local callOK, reader, writer = pcall(sys.io.pipe)
        if not callOK then return nil, tostring(reader) end
        local function hasClose(handle)
            local ok, closeMethod = pcall(function() return handle and handle.close end)
            return ok and type(closeMethod) == "function"
        end
        local readerOK, writerOK = hasClose(reader), hasClose(writer)
        if not readerOK or not writerOK then
            if readerOK then closeTestHandle(reader) end
            if writerOK then closeTestHandle(writer) end
            return nil, "invalid pipe endpoint"
        end
        return { r = reader, w = writer }
    end

    local allocatedPipes, pipelinePipeError = {}, nil
    for i = 1, 4 do
        local pair, pipeErr = allocateTestPipe()
        if not pair then
            pipelinePipeError = "pipe " .. tostring(i) .. ": " .. tostring(pipeErr)
            break
        end
        allocatedPipes[i] = pair
    end

    local pipelinePids = {}
    local pipelineSpawnError = pipelinePipeError
    local pipelineR1, pipelineW1 = allocatedPipes[1] and allocatedPipes[1].r, allocatedPipes[1] and allocatedPipes[1].w
    local pipelineR2, pipelineW2 = allocatedPipes[2] and allocatedPipes[2].r, allocatedPipes[2] and allocatedPipes[2].w
    local pipelineR3, pipelineW3 = allocatedPipes[3] and allocatedPipes[3].r, allocatedPipes[3] and allocatedPipes[3].w
    local pipelineErrR, pipelineErrW = allocatedPipes[4] and allocatedPipes[4].r, allocatedPipes[4] and allocatedPipes[4].w

    local function spawnPipelineStage(name, target, opts)
        local callOK, pid, spawnErr = pcall(sys.proc.spawn, name, target, opts)
        if not callOK then return nil, tostring(pid) end
        if not pid then return nil, tostring(spawnErr or "spawn failed") end
        pipelinePids[#pipelinePids + 1] = pid
        return pid
    end

    if not pipelineSpawnError and not builtinPipelineFileOK then
        pipelineSpawnError = "fixture creation failed: " .. tostring(builtinPipelineOpenErr)
    end
    if not pipelineSpawnError then
        local _, spawnErr = spawnPipelineStage("t_builtin_cat_source",
            "/sys/modules/shell/builtin_runner.lua", {
                caps = {},
                args = { "cat", "0", builtinPipelinePath },
                io = { stdout = pipelineW1, stderr = pipelineErrW },
            })
        pipelineSpawnError = spawnErr
    end
    if not pipelineSpawnError then
        local _, spawnErr = spawnPipelineStage("t_builtin_grep_middle", "/bin/grep.lua", {
            caps = {},
            args = { "needle" },
            io = { stdin = pipelineR1, stdout = pipelineW2, stderr = pipelineErrW },
        })
        pipelineSpawnError = spawnErr
    end
    if not pipelineSpawnError then
        local _, spawnErr = spawnPipelineStage("t_builtin_cat_sink",
            "/sys/modules/shell/builtin_runner.lua", {
                caps = {},
                args = { "cat", "1" },
                io = { stdin = pipelineR2, stdout = pipelineW3, stderr = pipelineErrW },
            })
        pipelineSpawnError = spawnErr
    end

    for _, pair in ipairs(allocatedPipes) do closeTestHandle(pair.w) end
    closeTestHandle(pipelineR1)
    closeTestHandle(pipelineR2)
    closeTestHandle(pipelineErrW)

    local builtinPipelineOutput, builtinPipelineReadError = nil, nil
    if not pipelineSpawnError and #pipelinePids == 3 then
        local outputParts = {}
        local deadline = sys.time.uptime() + 8
        while true do
            local remaining = deadline - sys.time.uptime()
            if remaining <= 0 then
                builtinPipelineReadError = "pipeline output timed out"
                break
            end
            local readOK, line, readErr = pcall(pipelineR3.readLine, remaining)
            if not readOK then
                builtinPipelineReadError = tostring(line)
                break
            end
            if line == nil then
                if readErr == "timeout" then builtinPipelineReadError = "pipeline output timed out" end
                break
            end
            outputParts[#outputParts + 1] = line .. "\n"
        end
        builtinPipelineOutput = table.concat(outputParts)
    end

    if pipelineSpawnError or builtinPipelineReadError or #pipelinePids ~= 3 then
        for _, pid in ipairs(pipelinePids) do
            if sys.proc.isAlive(pid) then pcall(sys.proc.kill, pid, sys.signals.SIGKILL) end
        end
    end
    closeTestHandle(pipelineR3)

    local pipelineResultsOK = not pipelineSpawnError and builtinPipelineFileOK
        and #pipelinePids == 3 and not builtinPipelineReadError
    for _, pid in ipairs(pipelinePids) do
        local waitCallOK, childOK, childCode, waitErr = pcall(sys.proc.wait, pid, 2)
        if not waitCallOK then
            pipelineResultsOK = false
        elseif childOK == nil and waitErr == "timeout" and sys.proc.isAlive(pid) then
            pcall(sys.proc.kill, pid, sys.signals.SIGKILL)
            childOK, childCode = sys.proc.wait(pid, 1)
        end
        if childOK ~= true or childCode ~= 0 then pipelineResultsOK = false end
    end

    local pipelineErrorOutput = ""
    if pipelineErrR then
        local errorParts = {}
        local errorDeadline = sys.time.uptime() + 1
        while true do
            local remaining = errorDeadline - sys.time.uptime()
            if remaining <= 0 then
                pipelineErrorOutput = "stderr drain timed out"
                break
            end
            local readOK, line, readErr = pcall(pipelineErrR.readLine, remaining)
            if not readOK then
                pipelineErrorOutput = tostring(line)
                break
            end
            if line == nil then
                if readErr == "timeout" then pipelineErrorOutput = "stderr drain timed out" end
                break
            end
            errorParts[#errorParts + 1] = line .. "\n"
        end
        if pipelineErrorOutput == "" then pipelineErrorOutput = table.concat(errorParts) end
    end
    closeTestHandle(pipelineErrR)
    if sys.fs.exists(builtinPipelinePath) then pcall(sys.fs.delete, builtinPipelinePath) end

    check(1523,
        pipelineResultsOK and builtinPipelineOutput == builtinPipelineExpected
        and pipelineErrorOutput == "",
        pipelineSpawnError or builtinPipelineReadError or pipelineErrorOutput
            or (not builtinPipelineFileOK and tostring(builtinPipelineOpenErr))
            or ("output bytes=" .. tostring(builtinPipelineOutput and #builtinPipelineOutput or 0)))

    local bgCdOriginalCwd = sys.proc.getCwd()
    local bgCdErrR, bgCdErrW = sys.io.pipe()
    local bgCdPipeReady = type(bgCdErrR) == "table" and type(bgCdErrW) == "table"
    local bgCdPid, bgCdSpawnErr = nil, nil
    if bgCdPipeReady then
        bgCdPid, bgCdSpawnErr = sys.proc.spawn("t_bg_builtin_cd",
            "/sys/modules/shell/builtin_runner.lua", {
                args = { "cd", "0", TMP_DIR },
                io = { stderr = bgCdErrW },
            })
        closeTestHandle(bgCdErrW)
    else
        closeTestHandle(bgCdErrR)
        closeTestHandle(bgCdErrW)
    end
    local bgCdOK, bgCdCode, bgCdWaitErr = nil, nil, nil
    if bgCdPid then bgCdOK, bgCdCode, bgCdWaitErr = sys.proc.wait(bgCdPid, 2) end
    local bgCdErrorOutput = ""
    if bgCdPipeReady then
        local readOK, result = pcall(bgCdErrR.readAll)
        if readOK then bgCdErrorOutput = result or "" else bgCdErrorOutput = tostring(result) end
        closeTestHandle(bgCdErrR)
    else
        bgCdErrorOutput = "stderr pipe unavailable"
    end
    check(1524,
        bgCdPid ~= nil and bgCdOK == true and bgCdCode == 0,
        tostring(bgCdSpawnErr or bgCdWaitErr or bgCdCode))
    check(1525,
        bgCdPipeReady and bgCdOK == true and bgCdCode == 0
        and sys.proc.getCwd() == bgCdOriginalCwd and bgCdErrorOutput == "",
        "cwd=" .. tostring(sys.proc.getCwd()) .. " stderr=" .. tostring(bgCdErrorOutput))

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
    check(723,
        okEpR == true and codeEpR == 0 and okEpW == true and codeEpW == 0,
        "R=" .. tostring(codeEpR) .. " W=" .. tostring(codeEpW))
end

local function testVfs()

    check(730,
        sys.fs.resolve("/a/b/../c/./d\\e") == "/a/c/d/e" and sys.fs.resolve("/../../..") == "/")

    check(733,
        sys.fs.isProtected("/")
        and sys.fs.isProtected("/boot/kernel.lua")
        and sys.fs.isProtected("/sys/init.lua")
        and sys.fs.isProtected("/etc/modules.json")
        and sys.fs.isProtected("/bin/edit.lua")
        and sys.fs.isProtected("/lib/fmt.lua")
        and sys.fs.isProtected("/startup.lua")
        and sys.fs.isProtected("/Boot. /evil.lua")
        and not sys.fs.isProtected("/tmp/ok.txt"))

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
    check(756, okFG == true and codeFG == 0)

    local fImmediate = TMP_DIR .. "/immediate.txt"
    local hImmediateW = sys.fs.open(fImmediate, "w")
    hImmediateW.write("visible-before-flush")
    local hImmediateR = sys.fs.open(fImmediate, "r")
    local immediateData = hImmediateR and hImmediateR.readAll() or nil
    if hImmediateR then hImmediateR.close() end
    hImmediateW.close()
    check(765, immediateData == "visible-before-flush")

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
    check(779,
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
    check(791, b1 == 0 and b2 == 65 and b3 == 255 and b4 == nil)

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
    check(808, hitQuota and okReclaim)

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
    check(820, quotaAOk == true and quotaBOk == false)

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
    check(834,
        replaceOk == true and replacedData == "new"
        and not sys.fs.exists(fReplaceTmp)
        and missingReplaceOk == false and preservedData == "new")
    sys.fs.delete(fReplaceDst)

    local dTmp = sys.fs.delete("/tmp")
    local dProc = sys.fs.delete("/proc")
    local dDev = sys.fs.delete("/dev")
    check(843,
        dTmp == false and dProc == false and dDev == false)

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
    check(858, procOk and procRo)

    local hNullW = sys.fs.open("/dev/null", "w")
    if hNullW then hNullW.writeLine("discard"); hNullW.close() end
    local hNullR = sys.fs.open("/dev/null", "r")
    local nullData = hNullR and hNullR.readAll() or nil
    if hNullR then hNullR.close() end
    local hNullBad = sys.fs.open("/dev/null", "invalid_mode")
    check(866,
        hNullW ~= nil and nullData == "" and hNullBad == nil)
end

local function testCoreResources()

    local resourceApi = sys.proc.resourceStats
    check(873, type(resourceApi) == "function")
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
    check(886,
        registered, probeErr or ("before=" .. tostring(beforeHandles)
            .. " opened=" .. tostring(openedHandles)))
    check(889,
        afterHandles == beforeHandles)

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
    check(924,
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
    check(993,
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

local function testSharedLibs()

    local fmt = sys.lib.require("fmt")
    check(1013,
        type(fmt) == "table"
        and not pcall(function() fmt.padRight = nil end)
        and not pcall(rawset, fmt, "hack", 1))

    check(1018,
        fmt.padRight("ab", 5) == "ab   "
        and fmt.padRight("abcdef", 3) == "abc"
        and fmt.padRight("abc", 0) == ""
        and fmt.padRight("abc", -5) == ""
        and fmt.padRight("abc", nil) == ""
        and fmt.padLeft("7", 3) == "  7"
        and fmt.padLeft("abc", -2) == "")

    check(1027,
        fmt.duration(0) == "00:00:00"
        and fmt.duration(3661) == "01:01:01"
        and fmt.duration(-42) == "00:00:00"
        and fmt.duration(nil) == "00:00:00")

    local uiLib = sys.lib.require("ui")
    check(1034,
        type(uiLib) == "table" and uiLib.version == "1.6.2"
        and uiLib.apiVersion == 1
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
        and not pcall(function() uiLib.apiVersion = 2 end)
        and not pcall(function() uiLib.theme.headerBackground = "f" end)
        and not pcall(rawset, uiLib, "hack", true))

    local sysmonLayout = sys.lib.require("sysmon_layout")
    local testTheme = {
        foreground = "0", sectionForeground = "b", warningForeground = "e",
        mutedForeground = "8", successForeground = "5", errorForeground = "e",
    }
    check(1040,
        type(sysmonLayout) == "table"
        and sysmonLayout.isCompact(71) == true
        and sysmonLayout.isCompact(72) == false
        and sysmonLayout.resolveForeground("0", testTheme) == "0"
        and sysmonLayout.resolveForeground("4", testTheme) == "b"
        and sysmonLayout.resolveForeground("6", testTheme) == "e"
        and sysmonLayout.resolveForeground("8", testTheme) == "8"
        and sysmonLayout.resolveForeground("a", testTheme) == "5"
        and sysmonLayout.resolveForeground("e", testTheme) == "e"
        and sysmonLayout.resolveForeground("c", testTheme) == "c")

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
            and type(ui.drawCommandBar) == "function"
            and type(ui.layoutCommandBar) == "function"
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
    check(1109, uiCreateOk)

    local badMod = sys.lib.tryRequire("../etc/modules")
    check(1112, badMod == nil)
end


local function testShellBuiltins()
    local libraryOK, shellBuiltins = pcall(sys.lib.require, "shell_builtins")
    check(1531,
        libraryOK and type(shellBuiltins) == "table"
        and type(shellBuiltins.commands) == "table"
        and type(shellBuiltins.commands.cat) == "function"
        and type(shellBuiltins.commands.stats) == "function",
        tostring(shellBuiltins))
    if not libraryOK or type(shellBuiltins) ~= "table" or type(shellBuiltins.commands) ~= "table"
        or type(shellBuiltins.commands.cat) ~= "function" then
        return
    end

    local function runFakeCat(handle, args, stdinHandle, writer)
        local output, errors = {}, {}
        local fakeWriter = writer or {
            isTTY = false,
            write = function(chunk)
                output[#output + 1] = chunk
                return true
            end,
        }
        local fakeSys = {
            fs = {
                open = function(path, mode)
                    if path ~= "/fake-input" or mode ~= "r" then return nil, "unexpected open" end
                    return handle
                end,
            },
        }
        local ctx = {
            stdin = stdinHandle,
            stdout = fakeWriter,
            out = function() end,
            err = function(message) errors[#errors + 1] = tostring(message) end,
        }
        shellBuiltins.commands.cat(fakeSys, args or { "cat", "/fake-input" }, ctx)
        return table.concat(output), errors
    end

    local streamPayload = string.rep("Nyx\0OS\r\n", 14000)
    local streamPos, streamReads, streamMaxRequest, streamClosed = 1, 0, 0, false
    local streamHandle = {
        read = function(count)
            streamReads = streamReads + 1
            streamMaxRequest = math.max(streamMaxRequest, count or 0)
            if streamPos > #streamPayload then return nil end
            local chunk = streamPayload:sub(streamPos, streamPos + count - 1)
            streamPos = streamPos + #chunk
            return chunk
        end,
        close = function() streamClosed = true; return true end,
    }
    local streamedOutput, streamErrors = runFakeCat(streamHandle)
    check(1532,
        streamedOutput == streamPayload and streamReads > 2 and streamMaxRequest > 0
        and streamMaxRequest <= 8192 and streamClosed and #streamErrors == 0,
        "reads=" .. tostring(streamReads) .. " max=" .. tostring(streamMaxRequest)
            .. " closed=" .. tostring(streamClosed))

    local detachedClosed = false
    local detachedHandle = {
        read = function() error("device detached") end,
        close = function() detachedClosed = true; return true end,
    }
    local detachedOutput, detachedErrors = runFakeCat(detachedHandle)
    check(1533,
        detachedOutput == "" and detachedClosed and #detachedErrors == 1
        and detachedErrors[1]:find("Read error:", 1, true) ~= nil
        and detachedErrors[1]:find("device detached", 1, true) ~= nil,
        table.concat(detachedErrors, "; "))

    local returnedErrorClosed = false
    local returnedErrorHandle = {
        read = function() return nil, "detached media" end,
        close = function() returnedErrorClosed = true; return true end,
    }
    local returnedErrorOutput, returnedErrorMessages = runFakeCat(returnedErrorHandle)
    check(1534,
        returnedErrorOutput == "" and returnedErrorClosed and #returnedErrorMessages == 1
        and returnedErrorMessages[1]:find("detached media", 1, true) ~= nil,
        table.concat(returnedErrorMessages, "; "))

    local closeFailureHandle = {
        read = function() return nil end,
        close = function() return false, "close refused" end,
    }
    local closeFailureOutput, closeFailureMessages = runFakeCat(closeFailureHandle)
    check(1535,
        closeFailureOutput == "" and #closeFailureMessages == 1
        and closeFailureMessages[1]:find("Close error:", 1, true) ~= nil
        and closeFailureMessages[1]:find("close refused", 1, true) ~= nil,
        table.concat(closeFailureMessages, "; "))

    local lazyLookupClosed = false
    local lazyLookupHandle = setmetatable({}, {
        __index = function(_, key)
            if key == "read" then error("device detached during method lookup") end
            if key == "close" then
                return function() lazyLookupClosed = true; return true end
            end
        end,
    })
    local lazyLookupOutput, lazyLookupErrors = runFakeCat(lazyLookupHandle)
    check(1536,
        lazyLookupOutput == "" and lazyLookupClosed and #lazyLookupErrors == 1
        and lazyLookupErrors[1]:find("device detached during method lookup", 1, true) ~= nil,
        table.concat(lazyLookupErrors, "; "))

    local thrownWriterClosed, thrownWriterReads = false, 0
    local thrownWriterHandle = {
        read = function()
            thrownWriterReads = thrownWriterReads + 1
            return "first chunk"
        end,
        close = function() thrownWriterClosed = true; return true end,
    }
    local throwingWriter = { isTTY = false, write = function() error("output detached") end }
    local thrownWriterOutput, thrownWriterErrors = runFakeCat(thrownWriterHandle,
        { "cat", "/fake-input" }, nil, throwingWriter)
    check(1537,
        thrownWriterOutput == "" and thrownWriterReads == 1 and thrownWriterClosed
        and #thrownWriterErrors == 1
        and thrownWriterErrors[1]:find("Write error:", 1, true) ~= nil
        and thrownWriterErrors[1]:find("output detached", 1, true) ~= nil,
        table.concat(thrownWriterErrors, "; "))

    local brokenClosed, brokenReadCalls = false, 0
    local brokenHandle = {
        read = function()
            brokenReadCalls = brokenReadCalls + 1
            return "first chunk"
        end,
        close = function() brokenClosed = true; return true end,
    }
    local brokenWriter = {
        isTTY = false,
        write = function() return false, "Broken pipe" end,
    }
    local brokenOutput, brokenErrors = runFakeCat(brokenHandle,
        { "cat", "/fake-input" }, nil, brokenWriter)
    check(1538,
        brokenOutput == "" and brokenReadCalls == 1 and brokenClosed and #brokenErrors == 0)

    local nilReturningOutput = {}
    local nilReturningWriter = {
        isTTY = false,
        write = function(chunk)
            nilReturningOutput[#nilReturningOutput + 1] = chunk
            return nil 
        end,
    }
    local nilReturningRead = false
    local nilReturningHandle = {
        read = function()
            if nilReturningRead then return nil end
            nilReturningRead = true
            return "nil-return-writer"
        end,
        close = function() return true end,
    }
    local _, nilReturningErrors = runFakeCat(nilReturningHandle,
        { "cat", "/fake-input" }, nil, nilReturningWriter)
    check(1539,
        table.concat(nilReturningOutput) == "nil-return-writer" and #nilReturningErrors == 0,
        table.concat(nilReturningErrors, "; "))

    local stdinPayload = "binary\0stdin\r\nwithout-final-newline"
    local stdinPos = 1
    local fakeStdin = {
        read = function(count)
            if stdinPos > #stdinPayload then return nil end
            local chunk = stdinPayload:sub(stdinPos, stdinPos + count - 1)
            stdinPos = stdinPos + #chunk
            return chunk
        end,
    }
    local stdinOutput, stdinErrors = runFakeCat(nil, { "cat" }, fakeStdin)
    check(1540, stdinOutput == stdinPayload and #stdinErrors == 0)
end

local function testVfsMountIdentity()
    local handle, openErr = sys.fs.open("/sys/vfs/init.lua", "r")
    if not handle then
        check(1579, false, "open VFS source: " .. tostring(openErr))
        return
    end
    local readOK, source = pcall(handle.readAll)
    local closeOK, closeResult = pcall(handle.close)
    if not readOK or type(source) ~= "string" or not closeOK or closeResult == false then
        check(1580, false, "read/close VFS source")
        return
    end

    local moduleEnv = {
        coroutine = coroutine,
        error = error, ipairs = ipairs, math = math, next = next, pairs = pairs,
        pcall = pcall, string = string, table = table, tonumber = tonumber,
        tostring = tostring, type = type,
    }
    local chunk, compileErr = load(source, "@/sys/vfs/init.lua", "t", moduleEnv)
    if not chunk then
        check(1581, false, "compile VFS source: " .. tostring(compileErr))
        return
    end
    local nativeDriveRoots = { ["/disk"] = true, ["/disk1"] = true, ["/network"] = true }
    local rootEntries = { "bin", "disk", "disk1", "diskette", "mnt", "network" }
    local function fakeHostPath(path)
        path = tostring(path or ""):gsub("\\", "/")
        if path:sub(1, 1) ~= "/" then path = "/" .. path end
        return path
    end
    local fakeHostFs = {
        exists = function(path)
            path = fakeHostPath(path)
            return path == "/" or path == "/disk" or path:sub(1, 6) == "/disk/"
                or path == "/disk1" or path:sub(1, 7) == "/disk1/"
                or path == "/diskette" or path:sub(1, 10) == "/diskette/"
                or path == "/network" or path:sub(1, 9) == "/network/"
        end,
        isDir = function(path)
            path = fakeHostPath(path)
            return path == "/" or path == "/disk" or path == "/disk1"
                or path == "/diskette" or path == "/network"
        end,
        list = function(path)
            path = fakeHostPath(path)
            if path == "/" then return rootEntries end
            if path == "/disk" then return { "native.txt" } end
            if path == "/diskette" then return { "ordinary.txt" } end
            if path == "/network" then return { "share.txt" } end
            return {}
        end,
        open = function(path)
            path = fakeHostPath(path)
            if path == "/disk/native.txt" or path == "/diskette/ordinary.txt" then
                return { readAll = function() return path end, close = function() return true end }
            end
            return nil, "not present in mount-identity harness"
        end,
        makeDir = function() return true end,
        delete = function() return true end,
        move = function() return true end,
        isDriveRoot = function(path)
            return nativeDriveRoots[fakeHostPath(path)] == true
        end,
        getDrive = function(path)
            path = fakeHostPath(path)
            if path == "/" then return "hdd" end
            local first = path:match("^/([^/]+)")
            if first and nativeDriveRoots["/" .. first] then return first end
            if first == "rom" then return "rom" end
            return "hdd"
        end,
    }
    local ctx = {
        hostFs = fakeHostFs,
        getUptime = function() return 1 end,
        getVersion = function() return "test" end,
        getKlog = function() return {} end,
        getProcs = function() return {} end,
        getStats = function() return { uptime = 1, procCount = 0, totalCpuMs = 0,
            totalResumes = 0, totalEvents = 0, priorityNames = {} } end,
        getLocks = function() return {} end,
        getClaims = function() return {} end,
        getHardware = function() return {}, {} end,
        getResources = function() return {} end,
        getScheduler = function() return {} end,
        getIPC = function() return {} end,
        getQuotas = function() return {} end,
        getMetrics = function() return {} end,
        getRecovery = function() return {} end,
    }
    local vfsLoadOK, vfs = pcall(chunk, ctx)
    if not vfsLoadOK or type(vfs) ~= "table" then
        check(1582, false, "initialize VFS harness: " .. tostring(vfs))
        return
    end

    local firstOK, firstId = vfs.mountHostSubdirOwned(
        "/mnt/identity-test", "disk_one", false)
    local function findMount(path)
        for _, entry in ipairs(vfs.mounts()) do
            if entry.path == path then return entry end
        end
        return nil
    end
    local firstMount = findMount("/mnt/identity-test")
    check(1583, firstOK == true and type(firstId) == "number"
        and firstMount ~= nil and firstMount.id == firstId,
        "VFS did not expose the identity of the first host mount")

    local occupiedMountOK, occupiedMountErr = vfs.mountHostSubdirOwned(
        "/mnt/identity-test", "occupied_replacement", false)
    local afterOccupiedMount = findMount("/mnt/identity-test")
    check(1591, occupiedMountOK == false and occupiedMountErr == "Mount point occupied"
        and afterOccupiedMount ~= nil and afterOccupiedMount.id == firstId,
        "VFS vacant-target compare-and-swap replaced an occupied mount")

    local staleMountOK, staleMountErr = vfs.mountHostSubdirOwned(
        "/mnt/identity-test", "stale_replacement", firstId + 1000)
    local afterStaleMount = findMount("/mnt/identity-test")
    check(1586, staleMountOK == false and staleMountErr == "Mount ownership changed"
        and afterStaleMount ~= nil and afterStaleMount.id == firstId,
        "VFS mount compare-and-swap replaced a mount after ownership changed")

    local staleUnmountOK, staleUnmountErr = vfs.unmountOwned(
        "/mnt/identity-test", firstId + 1000)
    local afterStaleUnmount = findMount("/mnt/identity-test")
    check(1587, staleUnmountOK == false and staleUnmountErr == "Mount ownership changed"
        and afterStaleUnmount ~= nil and afterStaleUnmount.id == firstId,
        "VFS owned unmount removed a mount with a stale identity")

    local secondOK, secondId = vfs.mountHostSubdirOwned(
        "/mnt/identity-test", "disk_two", firstId)
    local secondMount = findMount("/mnt/identity-test")
    check(1584, secondOK == true and type(secondId) == "number"
        and secondId ~= firstId and secondMount ~= nil and secondMount.id == secondId,
        "VFS did not issue a new identity for same-path/same-fstype replacement")

    local staleSecondUnmountOK, staleSecondUnmountErr = vfs.unmountOwned(
        "/mnt/identity-test", firstId)
    local afterStaleSecondUnmount = findMount("/mnt/identity-test")
    check(1585, staleSecondUnmountOK == false
        and staleSecondUnmountErr == "Mount ownership changed"
        and afterStaleSecondUnmount ~= nil and afterStaleSecondUnmount.id == secondId,
        "stale owner was able to unmount a replacement mount")

    if secondMount then secondMount.id = -1 end
    local snapshotAfterMutation = findMount("/mnt/identity-test")
    check(1588, snapshotAfterMutation ~= nil and snapshotAfterMutation.id == secondId,
        "mount identity snapshot mutation leaked into the VFS mount table")

    local exactUnmountOK, exactUnmountErr = vfs.unmountOwned("/mnt/identity-test", secondId)
    check(1592, exactUnmountOK == true and exactUnmountErr == nil
        and findMount("/mnt/identity-test") == nil,
        "VFS owned unmount rejected the current identity or left the mount installed")

    local legacyMountOK, legacyMountSecond = vfs.mountHostSubdir(
        "/mnt/legacy-contract-test", "legacy_disk")
    check(1593, legacyMountOK == true and legacyMountSecond == nil,
        "legacy mountHostSubdir return contract changed")
    if legacyMountOK then vfs.unmount("/mnt/legacy-contract-test") end

    local rootList = vfs.list("/") or {}
    local rootHasNativeAlias = false
    local rootHasOrdinaryDiskName = false
    local rootHasUnrelatedMount = false
    for _, name in ipairs(rootList) do
        if name == "disk" or name == "disk1" then rootHasNativeAlias = true end
        if name == "diskette" then rootHasOrdinaryDiskName = true end
        if name == "network" then rootHasUnrelatedMount = true end
    end
    check(1594, not rootHasNativeAlias and rootHasOrdinaryDiskName and rootHasUnrelatedMount,
        "root listing exposed native disk aliases or hid an ordinary directory/unrelated mount")
    check(1595, not vfs.exists("/disk") and not vfs.isDir("/disk")
        and not vfs.exists("/disk1"),
        "native CC:Tweaked drive roots remained visible through root VFS")
    local hiddenNativeList, hiddenNativeListErr = vfs.list("/disk")
    local hiddenNativeRead, hiddenNativeReadErr = vfs.open("/disk/native.txt", "r")
    check(1596, hiddenNativeList == nil and hiddenNativeListErr == "Native drive mounts are exposed under /mnt"
        and hiddenNativeRead == nil and hiddenNativeReadErr == "Native drive mounts are exposed under /mnt",
        "native drive aliases remained accessible through direct path operations")
    local disketteList = vfs.list("/diskette")
    local disketteHandle = vfs.open("/diskette/ordinary.txt", "r")
    local ordinaryDirectoryVisible = vfs.exists("/diskette") and vfs.isDir("/diskette")
        and disketteList ~= nil and disketteList[1] == "ordinary.txt"
        and disketteHandle ~= nil
    if disketteHandle then pcall(disketteHandle.close) end
    local unrelatedMountVisible = vfs.exists("/network") and vfs.isDir("/network")
        and vfs.list("/network")[1] == "share.txt"
    check(1597, ordinaryDirectoryVisible and unrelatedMountVisible,
        "ordinary /diskette directory or unrelated /network mount was incorrectly hidden")
    check(1598, vfs.makeDir("/disk/should-not-exist") == false
        and vfs.delete("/disk/native.txt") == false
        and vfs.replace("/disk/native.txt", "/diskette/ordinary.txt") == false,
        "mutating operations bypassed native-drive namespace hiding")

    local diskAliasMountOK, diskAliasMountId = vfs.mountHostSubdirOwned(
        "/mnt/drive_0", "disk", false)
    local mountedAliasList = vfs.list("/mnt/drive_0")
    local mountedAliasRead = vfs.open("/mnt/drive_0/native.txt", "r")
    check(1599, diskAliasMountOK == true and type(diskAliasMountId) == "number"
        and mountedAliasList ~= nil and mountedAliasList[1] == "native.txt"
        and mountedAliasRead ~= nil,
        "canonical /mnt mount was hidden together with the native root alias")
    if mountedAliasRead then pcall(mountedAliasRead.close) end
    if diskAliasMountOK then vfs.unmountOwned("/mnt/drive_0", diskAliasMountId) end

    nativeDriveRoots["/disk"] = nil
    local detachedRootList = vfs.list("/") or {}
    local detachedDiskVisible = false
    for _, name in ipairs(detachedRootList) do
        if name == "disk" then detachedDiskVisible = true end
    end
    check(1600, vfs.exists("/disk") and detachedDiskVisible,
        "VFS hid an ordinary directory after the native disk mount was detached")
    nativeDriveRoots["/disk"] = true

    local fallbackHostFs = {}
    for key, value in pairs(fakeHostFs) do fallbackHostFs[key] = value end
    fallbackHostFs.isDriveRoot = nil
    local fallbackCtx = {}
    for key, value in pairs(ctx) do fallbackCtx[key] = value end
    fallbackCtx.hostFs = fallbackHostFs
    local fallbackOK, fallbackVfs = pcall(chunk, fallbackCtx)
    local fallbackDiskHidden = fallbackOK and type(fallbackVfs) == "table"
        and fallbackVfs.exists("/disk") == false
        and fallbackVfs.exists("/diskette") == true
        and fallbackVfs.exists("/network") == true
    check(1601, fallbackDiskHidden,
        "getDrive compatibility fallback failed to distinguish a native drive root")
end

local function testStorageMountManager()
    local handle, openErr = sys.fs.open("/boot/storage_mount_manager.lua", "r")
    if not handle then
        check(1551, false, "open storage manager: " .. tostring(openErr))
        return
    end

    local readOK, source = pcall(handle.readAll)
    local closeOK, closeResult = pcall(handle.close)
    if not readOK or type(source) ~= "string" or not closeOK or closeResult == false then
        check(1552, false, "read/close storage manager source")
        return
    end

    local moduleEnv = {
        coroutine = coroutine,
        error = error, ipairs = ipairs, math = math, pairs = pairs, pcall = pcall,
        string = string, table = table, tonumber = tonumber, tostring = tostring, type = type,
    }
    local chunk, compileErr = load(source, "@/boot/storage_mount_manager.lua", "t", moduleEnv)
    if not chunk then
        check(1553, false, "compile storage manager: " .. tostring(compileErr))
        return
    end

    local factoryOK, factory = pcall(chunk)
    if not factoryOK or type(factory) ~= "function" then
        check(1554, false, "load storage manager factory: " .. tostring(factory))
        return
    end

    local present = {
        left = true, right = true, up = true, a = true, z = true,
        modem = true, top = true, race_attach = true, race_detach = true,
    }
    local mediaPaths = {
        left = "disk_left", right = "disk_right", up = "disk_up",
        a = "disk_a", z = "disk_z", modem = "disk_modem", top = "disk_top",
        race_attach = "disk_race_attach", race_detach = "disk_race_detach",
    }
    local mountState, mountCalls, unmountCalls, recoverCalls = {}, 0, 0, 0
    local nextFakeMountId = 1
    local mountOrder, failNextMount = {}, false
    local failMountPathQuery, failMountTableQuery = false, false
    local failRecoveryAttempts = 0
    local raceAfterMounts = nil
    local fakePeripheral = {
        isPresent = function(name) return present[name] == true end,
        call = function(name, method)
            if method ~= "getMountPath" then error("unexpected peripheral method") end
            if failMountPathQuery then error("injected mount-path query failure") end
            return mediaPaths[name]
        end,
    }
    local fakeVfs = {
        mounts = function()
            if failMountTableQuery then error("injected mount-table failure") end
            local out = {}
            for path, entry in pairs(mountState) do
                out[#out + 1] = { id = entry.id, path = path, fstype = entry.fstype }
            end

            if raceAfterMounts then
                mountState[raceAfterMounts.path] = raceAfterMounts.entry
                raceAfterMounts = nil
            end
            return out
        end,
        mountHostSubdirOwned = function(target, hostPath, expectedMountId)
            mountCalls = mountCalls + 1
            mountOrder[#mountOrder + 1] = target:sub(6)
            if failNextMount then
                failNextMount = false
                return false, "injected mount failure"
            end
            local current = mountState[target]
            if expectedMountId == false then
                if current then return false, "Mount point occupied" end
            elseif not current or current.id ~= expectedMountId then
                return false, "Mount ownership changed"
            end
            local mountId = nextFakeMountId
            nextFakeMountId = nextFakeMountId + 1
            mountState[target] = { id = mountId, fstype = "diskfs", hostPath = hostPath }
            return true, mountId
        end,
        unmountOwned = function(target, expectedMountId)
            local current = mountState[target]
            if not current then return false, "Mount not found" end
            if current.id ~= expectedMountId then return false, "Mount ownership changed" end
            mountState[target] = nil
            unmountCalls = unmountCalls + 1
            return true
        end,
        setRecoveryPending = function(target, expectedMountId, token)
            local entry = mountState[target]
            if not entry or entry.id ~= expectedMountId then return false, "Mount ownership changed" end
            if entry.recoveryToken and entry.recoveryToken ~= token then return false, "Recovery busy" end
            entry.recoveryToken = token
            return true
        end,
        cancelRecovery = function(token)
            token.cancelled = true
            for _, entry in pairs(mountState) do
                if entry.recoveryToken == token then entry.recoveryToken = nil end
            end
            return true
        end,
        recover = function(target, options, control)
            recoverCalls = recoverCalls + 1
            if control then control.yieldStep() end
            local mountedEntry = mountState[target]
            if mountedEntry then mountedEntry.recoveryToken = nil end
            if failRecoveryAttempts > 0 then
                failRecoveryAttempts = failRecoveryAttempts - 1
                return { restored = 0, failed = 1, incomplete = true, target = target }
            end
            return { restored = 1, failed = 0, incomplete = false, target = target,
                maxEntries = options.maxEntries, maxDepth = options.maxDepth }
        end,
    }

    local managerOK, manager = pcall(factory, {
        peripheral = fakePeripheral, vfs = fakeVfs,
        atomicSection = function(callback) return callback() end,
    })
    if not managerOK or type(manager) ~= "table" then
        check(1555, false, "initialize storage manager: " .. tostring(manager))
        return
    end
    local function drainStorageRecovery()
        for _ = 1, 8 do
            local _, pending = manager.stepRecoveries(1)
            if not pending then return end
        end
        error("storage recovery worker did not drain")
    end

    local firstOK, firstStatus = manager.mount("left", { reason = "test", recover = true })
    drainStorageRecovery()
    check(1541, firstOK == true and firstStatus == "mounted"
        and mountCalls == 1 and recoverCalls == 1
        and mountState["/mnt/left"] ~= nil,
        "first mount: " .. tostring(firstStatus))

    local duplicateOK, duplicateStatus = manager.mount("left", { recover = true })
    check(1542, duplicateOK == true and duplicateStatus == "unchanged"
        and mountCalls == 1 and recoverCalls == 1,
        "duplicate attach repeated mount or recovery")

    mediaPaths.left = "disk_left_replaced"
    local replacedOK, replacedStatus = manager.mount("left", { recover = true })
    drainStorageRecovery()
    check(1543, replacedOK == true and replacedStatus == "mounted"
        and mountCalls == 2 and recoverCalls == 2
        and mountState["/mnt/left"].hostPath == "disk_left_replaced",
        "media replacement: " .. tostring(replacedStatus))

    mediaPaths.left = nil
    local noMediaOK, noMediaStatus = manager.mount("left", { recover = true })
    check(1544, noMediaOK == false and noMediaStatus == "no-media"
        and mountState["/mnt/left"] == nil and not manager.isManaged("left")
        and unmountCalls == 1,
        "no-media cleanup: " .. tostring(noMediaStatus))

    failRecoveryAttempts = 1
    local partialRecoveryOK, partialRecoveryStatus = manager.mount("top", { recover = true })
    drainStorageRecovery()
    local retryRecoveryOK, retryRecoveryStatus = manager.mount("top", { recover = true })
    drainStorageRecovery()
    local completeRecoveryOK, completeRecoveryStatus = manager.mount("top", { recover = true })
    check(1558, partialRecoveryOK and partialRecoveryStatus == "mounted"
        and retryRecoveryOK and retryRecoveryStatus == "unchanged"
        and completeRecoveryOK and completeRecoveryStatus == "unchanged"
        and recoverCalls == 4 and mountCalls == 3,
        "incomplete recovery was not retried exactly once: recover="
            .. tostring(recoverCalls) .. " mount=" .. tostring(mountCalls)
            .. " states=" .. tostring(partialRecoveryOK) .. "/" .. tostring(partialRecoveryStatus)
            .. "," .. tostring(retryRecoveryOK) .. "/" .. tostring(retryRecoveryStatus)
            .. "," .. tostring(completeRecoveryOK) .. "/" .. tostring(completeRecoveryStatus))

    failNextMount = true
    local failedMountOK, failedMountStatus = manager.mount("right", { recover = true })
    local retryMountOK, retryMountStatus = manager.mount("right", { recover = true })
    drainStorageRecovery()
    check(1545, failedMountOK == false and failedMountStatus == "mount-failed"
        and retryMountOK == true and retryMountStatus == "mounted"
        and manager.isManaged("right") and recoverCalls == 5,
        "mount retry: " .. tostring(failedMountStatus) .. "/" .. tostring(retryMountStatus))

    local rightPathBeforeQueryFailure = mountState["/mnt/right"].hostPath
    failMountPathQuery = true
    local pathQueryOK, pathQueryStatus = manager.mount("right", { recover = true })
    failMountPathQuery = false
    check(1556, pathQueryOK == false and pathQueryStatus == "mount-path-query-failed"
        and manager.isManaged("right")
        and mountState["/mnt/right"].hostPath == rightPathBeforeQueryFailure
        and recoverCalls == 5,
        "transient mount-path query changed existing mount: recover=" .. tostring(recoverCalls))

    failMountTableQuery = true
    local tableQueryOK, tableQueryStatus = manager.unmount("right", "test")
    failMountTableQuery = false
    check(1557, tableQueryOK == false and tableQueryStatus == "mount-table-unavailable"
        and manager.isManaged("right") and mountState["/mnt/right"] ~= nil,
        "failed mount-table inspection did not fail closed")

    mountState["/mnt/up"] = { id = 9000, fstype = "tmpfs", hostPath = "external" }
    local conflictOK, conflictStatus = manager.mount("up", { recover = true })
    check(1546, conflictOK == false and conflictStatus == "mount-point-occupied"
        and mountState["/mnt/up"].fstype == "tmpfs"
        and recoverCalls == 5,
        "occupied mount point: " .. tostring(conflictStatus))

    local unsafeOK, unsafeStatus = manager.mount("../escape", { recover = true })
    check(1547, unsafeOK == false and unsafeStatus == "invalid-peripheral-name"
        and mountState["/mnt/up"].fstype == "tmpfs")

    local beforeBootMounts = mountCalls
    local bootMounted, bootSkipped = manager.mountExisting({
        z = { category = "storage" },
        a = { category = "storage" },
        modem = { category = "modem_wireless" },
    })
    check(1548, bootMounted == 2 and bootSkipped == 0
        and mountCalls == beforeBootMounts + 2
        and mountOrder[#mountOrder - 1] == "a" and mountOrder[#mountOrder] == "z",
        "boot mounts not deterministic or non-storage device included")

    local markedRecovered = manager.markAllRecovered()
    local recoverCallsBeforeBootDuplicate = recoverCalls
    local bootDuplicateOK, bootDuplicateStatus = manager.mount("a", { recover = true })
    check(1559, markedRecovered == 4 and bootDuplicateOK
        and bootDuplicateStatus == "unchanged"
        and recoverCalls == recoverCallsBeforeBootDuplicate,
        "successful aggregate boot recovery was not recorded")

    local foreignDiskMountId = nextFakeMountId + 1000
    mountState["/mnt/right"] = {
        id = foreignDiskMountId, fstype = "diskfs", hostPath = "replacement-owner",
    }
    local lostOwnershipOK, lostOwnershipStatus = manager.unmount("right", "test eject")
    check(1549, lostOwnershipOK == false and lostOwnershipStatus == "mount-ownership-lost"
        and mountState["/mnt/right"].fstype == "diskfs"
        and mountState["/mnt/right"].id == foreignDiskMountId,
        "unmount removed a same-fstype mount owned by another subsystem")
    local foreignMountRetryOK, foreignMountRetryStatus = manager.mount("right", { recover = true })
    check(1577, foreignMountRetryOK == false and foreignMountRetryStatus == "mount-point-occupied"
        and mountState["/mnt/right"].id == foreignDiskMountId,
        "mount operation replaced a foreign diskfs after ownership was lost")

    local originalAMountId = mountState["/mnt/a"].id
    local foreignAMountId = nextFakeMountId + 2000
    mountState["/mnt/a"] = {
        id = foreignAMountId, fstype = "diskfs", hostPath = "external-diskfs-owner",
    }
    local sameTypeReplacementOK, sameTypeReplacementStatus = manager.mount("a", { recover = true })
    if sameTypeReplacementOK then drainStorageRecovery() end
    check(1578, sameTypeReplacementOK == false and sameTypeReplacementStatus == "mount-ownership-lost"
        and mountState["/mnt/a"].id == foreignAMountId
        and mountState["/mnt/a"].id ~= originalAMountId,
        "manager failed to detect same-fstype mount replacement")

    raceAfterMounts = {
        path = "/mnt/race_attach",
        entry = { id = 99001, fstype = "diskfs", hostPath = "foreign-attach" },
    }
    local raceAttachOK, raceAttachStatus = manager.mount("race_attach", { recover = false })
    check(1589, raceAttachOK == false and raceAttachStatus == "mount-point-occupied"
        and mountState["/mnt/race_attach"] ~= nil
        and mountState["/mnt/race_attach"].id == 99001,
        "mount manager replaced a foreign mount inserted after mount-table inspection")

    local raceDetachMounted, raceDetachMountStatus = manager.mount("race_detach", { recover = false })
    local ownedRaceDetachId = mountState["/mnt/race_detach"] and mountState["/mnt/race_detach"].id
    raceAfterMounts = {
        path = "/mnt/race_detach",
        entry = { id = 99002, fstype = "diskfs", hostPath = "foreign-detach" },
    }
    local raceDetachOK, raceDetachStatus = manager.unmount("race_detach", "injected race")
    check(1590, raceDetachMounted == true and raceDetachMountStatus == "mounted"
        and ownedRaceDetachId ~= nil
        and raceDetachOK == false and raceDetachStatus == "mount-ownership-lost"
        and mountState["/mnt/race_detach"] ~= nil
        and mountState["/mnt/race_detach"].id == 99002,
        "mount manager removed a foreign mount inserted after ownership inspection")

    local missingAtomicOK, missingAtomicError = pcall(factory, { vfs = fakeVfs })
    check(1602, missingAtomicOK == false
        and tostring(missingAtomicError):find("atomicSection", 1, true) ~= nil,
        "storage manager did not enforce its mandatory atomic-section dependency")

    local noPeripheralOK, noPeripheralManager = pcall(factory, {
        vfs = fakeVfs,
        peripheral = nil,
        atomicSection = function(callback) return callback() end,
    })
    local noPeripheralMountOK, noPeripheralMountStatus = false, "factory-failed"
    if noPeripheralOK and noPeripheralManager then
        noPeripheralMountOK, noPeripheralMountStatus = noPeripheralManager.mount("left")
    end
    check(1550, noPeripheralOK and noPeripheralMountOK == false
        and noPeripheralMountStatus == "peripheral-api-unavailable",
        "storage manager failed to tolerate an unavailable peripheral API")
end

local function testTtyIsolation()

    local tty = sys.registry.get("tty")
    if not tty then
        skip(1119, "tty service not registered")
        return
    end

    if type(tty.attachChild) == "function" then
        check(1124, true)
    else
        skip(1126, "TTY service must be restarted to load attachChild()")
    end

    local w, h = tty.getSize()
    local cx, cy = tty.getCursor(myTty)
    check(1131,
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
    check(1147, crossBlocked)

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
    check(1159,
        okBgTty == true and codeBgTty == 0)

    local okSelfAttach = tty.attach(myTty, me.pid)
    check(1163, okSelfAttach == false)
end

local function testWatchdog()
    
    local mode = sys.proc.watchdogMode and sys.proc.watchdogMode() or "cooperative-only"
    if mode ~= "instruction-hook" then
        skip(1170, "runtime exposes no safe debug instruction hook")
        return
    end

    local nested = coroutine.create(function()
        local n = 0
        while n < 30000 do n = n + 1 end
        return "nested-complete"
    end)
    local nestedOk, nestedResult = coroutine.resume(nested)
    check(1180,
        nestedOk == true and nestedResult == "nested-complete")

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
    check(1211,
        mainHogPid ~= nil and mainTickPid ~= nil
            and mainHogOk == true and mainHogCode == 0
            and mainTickOk == true and mainTickCode == 0
            and mainResultValue == "preempted",
        mainHogSpawnErr or mainTickSpawnErr or mainResultValue)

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
    check(1253,
        childHogPid ~= nil and childTickPid ~= nil
            and childHogOk == true and childHogCode == 0
            and childTickOk == true and childTickCode == 0
            and childResultValue == "preempted",
        childHogSpawnErr or childTickSpawnErr or childResultValue)
end

local function testWatchdogPolicy()
    local handle, openErr = sys.fs.open("/boot/watchdog_policy.lua", "r")
    if not handle then
        check(1560, false, "open watchdog policy: " .. tostring(openErr))
        return
    end

    local readOK, source = pcall(handle.readAll)
    local closeOK, closeResult = pcall(handle.close)
    if not readOK or type(source) ~= "string" or not closeOK or closeResult == false then
        check(1561, false, "read/close watchdog policy source")
        return
    end

    local moduleEnv = {
        error = error,
        math = math,
        tostring = tostring,
        type = type,
    }
    local chunk, compileErr = load(source, "@/boot/watchdog_policy.lua", "t", moduleEnv)
    if not chunk then
        check(1562, false, "compile watchdog policy: " .. tostring(compileErr))
        return
    end

    local factoryOK, factory = pcall(chunk)
    if not factoryOK or type(factory) ~= "function" then
        check(1563, false, "load watchdog policy factory: " .. tostring(factory))
        return
    end

    local policyOK, policy = pcall(factory, {
        maxDeferredHooks = 8,
        fallbackMinElapsedMs = 150,
        warningWindowSeconds = 30,
        warningsBeforeDemotion = 3,
        priorityNormal = sys.priority.NORMAL,
        priorityIdle = sys.priority.IDLE,
    })
    if not policyOK or type(policy) ~= "table" then
        check(1564, false, "initialize watchdog policy: " .. tostring(policy))
        return
    end

    local token = {}
    local normal = {
        priority = sys.priority.NORMAL,
        watchdogHooked = true,
        watchdogDeferredHooks = 0,
        watchdogPreemptions = 0,
        watchdogOverruns = 0,
        hogWarnings = 0,
        lastHogTime = 0,
    }

    policy.beginSlice(normal)
    policy.recordPreemption(normal)
    local ordinarySlice = policy.finishSlice(normal, {
        nowSeconds = 10,
        elapsedMs = 50,
        result = token,
        timeSliceToken = token,
    })
    check(1565,
        ordinarySlice.warned == false and normal.hogWarnings == 0
        and normal.watchdogOverruns == 0 and normal.watchdogPreemptions == 1,
        "ordinary instruction preemption was counted as an overrun")

    policy.beginSlice(normal)
    for _ = 1, 7 do policy.deferHook(normal, "kernel-critical-frame") end
    local belowLimit = policy.finishSlice(normal, {
        nowSeconds = 11,
        elapsedMs = 150,
        result = token,
        timeSliceToken = token,
    })
    check(1566,
        belowLimit.warned == false and normal.hogWarnings == 0
        and normal.watchdogLastDeferredHooks == 7,
        "sub-limit deferred hooks were penalized")

    policy.beginSlice(normal)
    local cooperativeYieldInHookMode = policy.finishSlice(normal, {
        nowSeconds = 11.5,
        elapsedMs = 250,
        result = "timer",
        timeSliceToken = token,
    })
    check(1574,
        cooperativeYieldInHookMode.warned == false and normal.hogWarnings == 0,
        "cooperative/native yield in hook mode was classified from coarse wall time")

    policy.beginSlice(normal)
    for _ = 1, 8 do policy.deferHook(normal, "preemption-disabled") end
    local firstOverrun = policy.finishSlice(normal, {
        nowSeconds = 12,
        elapsedMs = 50,
        result = token,
        timeSliceToken = token,
    })
    check(1567,
        firstOverrun.warned == true and firstOverrun.reason
            == "unpreemptible-instruction-budget:preemption-disabled"
        and normal.hogWarnings == 1 and normal.watchdogOverruns == 1
        and normal.priority == sys.priority.NORMAL,
        "unpreemptible instruction budget was not classified precisely")

    local secondOverrun, thirdOverrun
    for _ = 1, 2 do
        policy.beginSlice(normal)
        for _ = 1, 8 do policy.deferHook(normal, "kernel-critical-frame") end
        local result = policy.finishSlice(normal, {
            nowSeconds = 13 + _,
            elapsedMs = 50,
            result = token,
            timeSliceToken = token,
        })
        if _ == 1 then secondOverrun = result else thirdOverrun = result end
    end
    check(1568,
        secondOverrun.warned == true and thirdOverrun.warned == true
        and thirdOverrun.demoted == true
        and normal.priority == sys.priority.IDLE
        and normal.hogWarnings == 3,
        "repeated critical-section overruns did not trigger bounded demotion")

    local policyConfig = policy.config()
    check(1575,
        policyConfig.maxDeferredHooks == 8
        and policyConfig.fallbackMinElapsedMs == 150
        and policyConfig.warningsBeforeDemotion == 3,
        "watchdog policy diagnostics do not match configured thresholds")

    policy.beginSlice(normal)
    for _ = 1, 8 do policy.deferHook(normal, "kernel-critical-frame") end
    local decayedWarning = policy.finishSlice(normal, {
        nowSeconds = 100,
        elapsedMs = 50,
        result = token,
        timeSliceToken = token,
    })
    check(1576,
        decayedWarning.warned == true and decayedWarning.warnings == 1
        and normal.hogWarnings == 1 and decayedWarning.demoted == false,
        "watchdog warning count did not decay after the configured window")

    local fallback = {
        priority = sys.priority.NORMAL,
        watchdogHooked = false,
        watchdogDeferredHooks = 0,
        hogWarnings = 0,
        lastHogTime = 0,
    }
    policy.beginSlice(fallback)
    local oneTick = policy.finishSlice(fallback, {
        nowSeconds = 2,
        elapsedMs = 50,
        result = "timer",
        timeSliceToken = token,
    })
    check(1569,
        oneTick.warned == false and fallback.hogWarnings == 0,
        "single 50 ms CC:T clock quantum triggered fallback warning")

    policy.beginSlice(fallback)
    local twoTicks = policy.finishSlice(fallback, {
        nowSeconds = 3,
        elapsedMs = 100,
        result = "timer",
        timeSliceToken = token,
    })
    check(1570,
        twoTicks.warned == false and fallback.hogWarnings == 0,
        "two ticks did not preserve the quantisation safety margin")

    policy.beginSlice(fallback)
    local threeTicks = policy.finishSlice(fallback, {
        nowSeconds = 4,
        elapsedMs = 150,
        result = "timer",
        timeSliceToken = token,
    })
    check(1571,
        threeTicks.warned == true and threeTicks.reason == "cooperative-time-overrun"
        and fallback.hogWarnings == 1,
        "cooperative fallback did not detect a three-tick overrun")

    policy.beginSlice(fallback)
    local nestedPreemption = policy.finishSlice(fallback, {
        nowSeconds = 5,
        elapsedMs = 250,
        result = token,
        timeSliceToken = token,
    })
    check(1572,
        nestedPreemption.warned == false and fallback.hogWarnings == 1,
        "nested instruction-hook preemption was charged to cooperative fallback")

    local invalidOK = pcall(factory, { maxDeferredHooks = 0 })
    local invalidFallbackOK = pcall(factory, { fallbackMinElapsedMs = 0 })
    local invalidPriorityOK = pcall(factory, { priorityNormal = 2, priorityIdle = 2 })
    check(1573,
        invalidOK == false and invalidFallbackOK == false and invalidPriorityOK == false,
        "invalid watchdog thresholds or priorities were accepted")
end

local function testResourceLifecyclePolicies()
    local function readSource(path)
        local handle, openErr = sys.fs.open(path, "r")
        if not handle then return nil, "open: " .. tostring(openErr) end
        local readOK, source = pcall(handle.readAll)
        local closeOK, closeResult = pcall(handle.close)
        if not readOK then return nil, "read: " .. tostring(source) end
        if not closeOK or closeResult == false then
            return nil, "close: " .. tostring(closeResult)
        end
        if type(source) ~= "string" then return nil, "invalid source" end
        return source
    end

    local function loadFactory(path, env)
        local source, readErr = readSource(path)
        if not source then return nil, readErr end
        local chunk, compileErr = load(source, "@" .. path, "t", env)
        if not chunk then return nil, "compile: " .. tostring(compileErr) end
        local callOK, factory = pcall(chunk)
        if not callOK or type(factory) ~= "function" then
            return nil, "factory: " .. tostring(factory)
        end
        return factory
    end

    local resourceFactory, resourceFactoryErr = loadFactory("/boot/resource_manager.lua", {
        type = type, error = error, pairs = pairs, next = next, rawget = rawget,
        tostring = tostring, tonumber = tonumber, pcall = pcall,
        string = string, math = math, table = table,
    })
    local quotaFactory, quotaFactoryErr = loadFactory("/boot/quota_manager.lua", {
        type = type, error = error, pairs = pairs, next = next, rawget = rawget,
        tostring = tostring, tonumber = tonumber, string = string,
        math = math, table = table,
    })
    local timerFactory, timerFactoryErr = loadFactory("/boot/timer_resource.lua", {
        type = type, error = error, tostring = tostring, pcall = pcall, math = math,
    })

    if not resourceFactory or not quotaFactory or not timerFactory then
        check(1620, false, tostring(resourceFactoryErr) .. "; "
            .. tostring(quotaFactoryErr) .. "; " .. tostring(timerFactoryErr))
        return
    end

    local resources = resourceFactory()

    local auditRegistry = resources.create({ pid = 6188, name = "audit-registry" })
    local auditResourceId = resources.register(auditRegistry, "audit_probe",
        function() return true end, "audit-probe")
    local auditHealthy = resources.audit(auditRegistry)
    local auditHealthyOK = auditResourceId ~= nil and auditHealthy.ok == true
        and auditHealthy.total == 1 and auditHealthy.byKind.audit_probe == 1
    auditRegistry.count = auditRegistry.count + 1
    local auditDetectsCountDrift = resources.audit(auditRegistry)
    local auditCountMismatchReported = false
    for _, message in ipairs(auditDetectsCountDrift.errors or {}) do
        if type(message) == "string"
            and message:find("registry count mismatch", 1, true) then
            auditCountMismatchReported = true
            break
        end
    end
    auditRegistry.count = auditRegistry.count - 1
    local auditReleaseOK = resources.releaseAll(auditRegistry, "audit test")
    local auditEmpty = resources.audit(auditRegistry)
    local orphanAuditId = resources.registerOrphan("audit_probe", function() return true end,
        "audit-orphan", { pid = 6189, name = "audit-orphan" })
    local orphanAuditBefore = resources.auditOrphans()
    local orphanAuditRelease = resources.retryOrphans(8)
    local orphanAuditAfter = resources.auditOrphans()
    check(1632, auditHealthyOK and auditDetectsCountDrift.ok == false
        and auditCountMismatchReported and auditReleaseOK == 1
        and auditEmpty.ok == true and auditEmpty.total == 0
        and orphanAuditId ~= nil and orphanAuditBefore.ok == true
        and orphanAuditRelease == 1 and orphanAuditAfter.ok == true,
        "resource registry audit did not reconcile entries/index/counters")

    local malformedEntriesRegistry = resources.create({ pid = 6186, name = "bad-entries" })
    malformedEntriesRegistry.entries = false
    local malformedEntriesAudit = resources.audit(malformedEntriesRegistry)
    local malformedIndexRegistry = resources.create({ pid = 6187, name = "bad-index" })
    resources.register(malformedIndexRegistry, "audit_probe", function() return true end)
    malformedIndexRegistry.byKind = false
    local malformedIndexAudit = resources.audit(malformedIndexRegistry)
    check(1635,
        malformedEntriesAudit.ok == false and malformedEntriesAudit.errorCount > 0
        and malformedIndexAudit.ok == false and malformedIndexAudit.errorCount > 0,
        "resource audit did not safely report malformed registry tables")

    local cleanupObservations = {}
    local ownerManager = resourceFactory({
        onCleanupError = function(owner)
            cleanupObservations[#cleanupObservations + 1] = {
                pid = owner.pid,
                name = owner.name,
                ref = owner,
            }

            owner.pid = -1
            owner.name = "callback-mutated"
        end,
    })
    local mutableOwner = setmetatable({
        pid = 6190, name = "resource-owner-before", privateState = {},
    }, {
        __index = function() error("owner metatable must not execute", 0) end,
    })
    local ownerRegistry = ownerManager.create(mutableOwner)
    mutableOwner.pid = 6191
    mutableOwner.name = "resource-owner-after"
    local ownerResourceId = ownerManager.register(ownerRegistry, "owner_snapshot",
        function() return false, "expected cleanup retry" end, "owner-snapshot")
    local ownerReleaseOK = ownerManager.release(ownerRegistry, ownerResourceId, "snapshot test")
    local ownerRetryOK = ownerManager.release(ownerRegistry, ownerResourceId, "snapshot retry")
    local firstOwnerObservation = cleanupObservations[1]
    local secondOwnerObservation = cleanupObservations[2]
    local ownerCopyOK = ownerReleaseOK == false and ownerRetryOK == false
        and firstOwnerObservation ~= nil and secondOwnerObservation ~= nil
        and firstOwnerObservation.ref ~= secondOwnerObservation.ref
        and firstOwnerObservation.ref ~= mutableOwner
        and firstOwnerObservation.pid == 6190
        and secondOwnerObservation.pid == 6190
        and firstOwnerObservation.name == "resource-owner-before"
        and secondOwnerObservation.name == "resource-owner-before"
        and firstOwnerObservation.ref.privateState == nil
        and secondOwnerObservation.ref.privateState == nil
    check(1630, ownerCopyOK,
        "cleanup callback mutated retained owner provenance: "
            .. tostring(firstOwnerObservation and firstOwnerObservation.pid) .. "/"
            .. tostring(secondOwnerObservation and secondOwnerObservation.pid))

    local orphanOwner = { pid = 6192, name = "orphan-owner-before", privateState = {} }
    local orphanCalls = 0
    local orphanOwnerId = ownerManager.registerOrphan("owner_snapshot", function()
        orphanCalls = orphanCalls + 1
        return true
    end, "orphan-owner-snapshot", orphanOwner)
    orphanOwner.pid = 6193
    orphanOwner.name = "orphan-owner-after"
    local orphanOwnerSnapshot = ownerManager.orphanSnapshot()
    local orphanOwnerEntry = nil
    for i = 1, #(orphanOwnerSnapshot.resources or {}) do
        local entry = orphanOwnerSnapshot.resources[i]
        if entry.id == orphanOwnerId then orphanOwnerEntry = entry break end
    end
    local orphanSnapshotOK = orphanOwnerEntry ~= nil
        and orphanOwnerEntry.ownerPid == 6192
        and orphanOwnerEntry.ownerName == "orphan-owner-before"
    local orphanRetryReleased = ownerManager.retryOrphans(8)
    check(1631, orphanSnapshotOK and orphanRetryReleased == 1 and orphanCalls == 1
        and ownerManager.orphanSnapshot().total == 0,
        "orphan owner identity was not snapshotted at registration")

    local retryManager = resourceFactory()
    local retryBaseline = retryManager.orphanSnapshot()
    local retryManagerIsFresh = retryBaseline.total == 0
        and retryBaseline.retryCursor == 0
    local attempts = {}
    for i = 1, 10 do
        local orphanId = i
        retryManager.registerOrphan("retry_probe", function()
            attempts[orphanId] = (attempts[orphanId] or 0) + 1
            if orphanId <= 8 then return false, "persistent test failure" end
            return true
        end, "orphan:" .. tostring(orphanId), { pid = orphanId, name = "retry-probe" })
    end

    local released1, failed1, attempted1 = retryManager.retryOrphans(8)
    local released2, failed2, attempted2 = retryManager.retryOrphans(8)
    local retrySnapshot = retryManager.orphanSnapshot()
    check(1621,
        retryManagerIsFresh
        and released1 == 0 and failed1 == 8 and attempted1 == 8
        and released2 == 2 and failed2 == 6 and attempted2 == 8
        and attempts[9] == 1 and attempts[10] == 1
        and retrySnapshot.total == 8 and retrySnapshot.retryCursor == 6,
        string.format("fresh=%s baseline=%s/%s first=%s/%s/%s second=%s/%s/%s attempts9=%s attempts10=%s left=%s cursor=%s",
            tostring(retryManagerIsFresh), tostring(retryBaseline.total),
            tostring(retryBaseline.retryCursor),
            tostring(released1), tostring(failed1), tostring(attempted1),
            tostring(released2), tostring(failed2), tostring(attempted2),
            tostring(attempts[9]), tostring(attempts[10]),
            tostring(retrySnapshot.total), tostring(retrySnapshot.retryCursor)))

    local quotas = quotaFactory()
    local quotaOwnerInput = setmetatable({ pid = 6199, name = "quota-owner-before" }, {
        __index = function() error("quota owner metatable must not execute", 0) end,
    })
    local quotaAuditState = assert(quotas.createProcess(quotaOwnerInput))
    quotaOwnerInput.pid = 6200
    quotaOwnerInput.name = "quota-owner-after"
    local quotaOwnerSnapshot = quotas.snapshot(quotaAuditState)
    quotaOwnerSnapshot.owner.pid = -1
    quotaOwnerSnapshot.owner.name = "snapshot-mutated"
    local quotaOwnerAgain = quotas.snapshot(quotaAuditState)
    local auditLease = assert(quotas.acquire(quotaAuditState, "file_handles", 2))
    local auditGlobalLease = assert(quotas.acquireGlobal("timers", 2))
    local auditBeforeClose = quotas.audit()
    quotaAuditState.usage.file_handles = quotaAuditState.usage.file_handles + 1
    local quotaAuditDetectsDrift = quotas.audit()
    quotaAuditState.usage.file_handles = quotaAuditState.usage.file_handles - 1
    local auditResizeOK = quotas.resize(auditLease, 3)
    quotas.releaseAllLocal(quotaAuditState, { file_handles = true })
    local closedStateAudit = quotas.audit()
    local deniedAfterClose = quotas.acquire(quotaAuditState, "file_handles", 1)
    local downsizeAfterClose = quotas.resize(auditLease, 1)
    local releaseDeferred = quotas.release(auditLease)
    local releaseGlobal = quotas.release(auditGlobalLease)
    local auditAfterClose = quotas.audit()
    check(1633, quotaOwnerAgain.owner.pid == 6199
        and quotaOwnerAgain.owner.name == "quota-owner-before"
        and auditBeforeClose.ok == true and quotaAuditDetectsDrift.ok == false
        and auditResizeOK == true
        and closedStateAudit.ok == true and deniedAfterClose == nil
        and downsizeAfterClose == true and releaseDeferred == true
        and releaseGlobal == true and auditAfterClose.ok == true
        and auditAfterClose.processStates == 0 and auditAfterClose.activeLeases == 0,
        "quota owner snapshot or deferred-lease reconciliation failed")

    local malformedQuotaState = assert(quotas.createProcess({ pid = 6198, name = "malformed-quota-state" }))
    local malformedQuotaLease = assert(quotas.acquire(malformedQuotaState, "timers", 1))
    local savedLeaseSet = malformedQuotaState.leases
    malformedQuotaState.leases = false
    local malformedQuotaAudit = quotas.audit()
    malformedQuotaState.leases = savedLeaseSet
    local savedGlobalFlag = malformedQuotaLease.globalActive
    malformedQuotaLease.globalActive = "invalid"
    local malformedLeaseAudit = quotas.audit()
    malformedQuotaLease.globalActive = savedGlobalFlag
    local repairedQuotaAudit = quotas.audit()
    local malformedQuotaRelease = quotas.release(malformedQuotaLease)
    check(1636,
        malformedQuotaAudit.ok == false and malformedQuotaAudit.errorCount > 0
        and malformedLeaseAudit.ok == false and malformedLeaseAudit.errorCount > 0
        and repairedQuotaAudit.ok == true and malformedQuotaRelease == true
        and quotas.audit().ok == true,
        "quota audit did not safely detect malformed state/lease metadata")

    local quotaState = assert(quotas.createProcess({ pid = 6201, name = "timer-cleanup-test" }))
    local firstLease = assert(quotas.acquire(quotaState, "timers", 1))
    local firstRecord = { id = 6201, fired = false, wakeQueued = false }
    local firstTimerMap = { [6201] = firstRecord }
    local firstOwnerMap = { [6201] = {
        proc = { pid = 6201, state = "dead" }, record = firstRecord,
    } }
    local cancelCalls = 0
    local cancelMode = "fail"
    local timerResources = timerFactory({
        quotaManager = quotas,
        cancelTimer = function(timerId)
            cancelCalls = cancelCalls + 1
            if cancelMode == "fail" then return false, "simulated cancellation failure" end
            if cancelMode == "nil_success" then return nil end
            return true
        end,
    })
    local firstCleanup, firstCleanupErr = timerResources.createCleanup({
        timerId = 6201, timerMap = firstTimerMap, ownerMap = firstOwnerMap,
        record = firstRecord, quotaLease = firstLease,
    })
    if not firstCleanup then
        check(1624, false, firstCleanupErr)
        return
    end

    local firstOK, firstErr = firstCleanup("process exit")
    local firstUsage = quotas.snapshot(quotaState)
    local firstOwner = firstOwnerMap[6201]
    local failedCleanupState = firstOK == false
        and firstUsage.usage.timers == 1 and firstLease.active == true
        and firstTimerMap[6201] == firstRecord
        and firstOwner ~= nil and firstOwner.proc == nil

    firstRecord.fired = true
    firstOwnerMap[6201] = nil
    local recoveredOK, recoveredErr = firstCleanup("orphan retry")
    local recoveredUsage = quotas.snapshot(quotaState)
    local repeatedOK = firstCleanup("duplicate retry")
    check(1622,
        failedCleanupState and recoveredOK == true and repeatedOK == true
        and recoveredUsage.usage.timers == 0 and recoveredUsage.totalLeases == 0
        and firstLease.active == false and firstTimerMap[6201] == nil
        and firstOwnerMap[6201] == nil and cancelCalls == 1,
        tostring(firstErr) .. "; recovered=" .. tostring(recoveredOK)
            .. "; repeated=" .. tostring(repeatedOK)
            .. "; retryError=" .. tostring(recoveredErr)
            .. "; usage=" .. tostring(recoveredUsage.usage.timers))

    local secondLease = assert(quotas.acquire(quotaState, "timers", 1))
    local secondRecord = { id = 6202, fired = false, wakeQueued = false }
    local secondTimerMap = { [6202] = secondRecord }
    local secondOwnerMap = { [6202] = {
        proc = { pid = 6201, state = "running" }, record = secondRecord,
    } }
    local secondCleanup, secondCleanupErr = timerResources.createCleanup({
        timerId = 6202, timerMap = secondTimerMap, ownerMap = secondOwnerMap,
        record = secondRecord, quotaLease = secondLease,
    })
    if not secondCleanup then
        check(1625, false, secondCleanupErr)
        return
    end

    cancelMode = "fail"
    local secondFirstOK = secondCleanup("cancel requested")
    local ownerStillLive = secondOwnerMap[6202] ~= nil
        and secondOwnerMap[6202].proc ~= nil
    cancelMode = "nil_success"
    local secondRetryOK = secondCleanup("orphan retry")
    local secondRepeatOK = secondCleanup("duplicate retry")
    local finalUsage = quotas.snapshot(quotaState)
    check(1623,
        secondFirstOK == false and ownerStillLive
        and secondRetryOK == true and secondRepeatOK == true
        and secondTimerMap[6202] == nil and secondOwnerMap[6202] == nil
        and secondLease.active == false and finalUsage.usage.timers == 0
        and cancelCalls == 3,
        "timer cancellation retry was not idempotent")

    local exitResources = resourceFactory()
    local exitQuotaState = assert(quotas.createProcess({ pid = 6203, name = "timer-exit-test" }))
    local exitLease = assert(quotas.acquire(exitQuotaState, "timers", 1))
    local exitProc = { pid = 6203, state = "dead" }
    local exitRecord = { id = 6203, fired = false, wakeQueued = false }
    local exitTimerMap = { [6203] = exitRecord }
    local exitOwnerMap = { [6203] = { proc = exitProc, record = exitRecord } }

    local exitCancelCalls = 0
    local exitTimerResources = timerFactory({
        quotaManager = quotas,
        cancelTimer = function(timerId)
            exitCancelCalls = exitCancelCalls + 1
            return false, "simulated process-exit cancellation failure"
        end,
    })
    local exitCleanup, exitCleanupErr = exitTimerResources.createCleanup({
        timerId = 6203, timerMap = exitTimerMap, ownerMap = exitOwnerMap,
        record = exitRecord, quotaLease = exitLease,
    })
    if not exitCleanup then
        check(1627, false, exitCleanupErr)
        return
    end
    local exitRegistry = exitResources.create({ pid = 6203, name = "timer-exit-test" })
    local exitResourceId = assert(exitResources.register(
        exitRegistry, "timer", exitCleanup, "timer:6203"))
    local exitReleased, exitFailed, exitFailedKinds =
        exitResources.releaseAll(exitRegistry, "process exit")
    local pendingOrphans = exitResources.orphanSnapshot()
    quotas.releaseAllLocal(exitQuotaState, {
        timers = (exitFailedKinds.timer or 0) > 0,
        pipe_buffer_bytes = true,
    })
    local quotaPreserved = exitLease.active == true
        and quotas.snapshot(exitQuotaState).usage.timers == 1
    exitRecord.fired = true
    exitOwnerMap[6203] = nil 
    local orphanReleased, orphanFailed, orphanAttempted = exitResources.retryOrphans(8)
    local exitQuotaFinal = quotas.snapshot(exitQuotaState)
    local exitGlobalFinal = quotas.snapshotGlobal()
    local processExitLifecycleOK = exitResourceId ~= nil
        and exitReleased == 0 and exitFailed == 1
        and exitFailedKinds.timer == 1 and pendingOrphans.total == 1
        and quotaPreserved and exitCancelCalls == 1
        and orphanReleased == 1 and orphanFailed == 0
        and orphanAttempted == 1 and exitResources.orphanSnapshot().total == 0
        and exitLease.active == false and exitQuotaFinal.usage.timers == 0
        and exitQuotaFinal.totalLeases == 0 and exitGlobalFinal.usage.timers == 0
        and exitTimerMap[6203] == nil and exitOwnerMap[6203] == nil
    check(1626, processExitLifecycleOK,
        string.format("resource=%s released=%s failed=%s timerFailures=%s pending=%s "
            .. "quotaPreserved=%s cancelCalls=%s orphanReleased=%s orphanFailed=%s "
            .. "orphanAttempted=%s remaining=%s leaseActive=%s localUsage=%s "
            .. "leaseCount=%s globalUsage=%s timerMap=%s ownerMap=%s",
            tostring(exitResourceId), tostring(exitReleased), tostring(exitFailed),
            tostring(exitFailedKinds.timer), tostring(pendingOrphans.total),
            tostring(quotaPreserved), tostring(exitCancelCalls), tostring(orphanReleased),
            tostring(orphanFailed), tostring(orphanAttempted),
            tostring(exitResources.orphanSnapshot().total), tostring(exitLease.active),
            tostring(exitQuotaFinal.usage.timers), tostring(exitQuotaFinal.totalLeases),
            tostring(exitGlobalFinal.usage.timers), tostring(exitTimerMap[6203]),
            tostring(exitOwnerMap[6203])))

    local retryLease = { active = true }
    local retryTimerMap = { [6204] = { id = 6204, fired = false } }
    local retryRecord = retryTimerMap[6204]
    local retryOwnerMap = { [6204] = { proc = nil, record = retryRecord } }
    local quotaReleaseCalls, retryCancelCalls = 0, 0
    local retryTimerResources = timerFactory({
        quotaManager = {
            release = function(lease)
                quotaReleaseCalls = quotaReleaseCalls + 1
                if quotaReleaseCalls == 1 then return false, "simulated quota release failure" end
                lease.active = false
                return true
            end,
        },
        cancelTimer = function()
            retryCancelCalls = retryCancelCalls + 1
            return nil 
        end,
    })
    local retryCleanup, retryCleanupErr = retryTimerResources.createCleanup({
        timerId = 6204, timerMap = retryTimerMap, ownerMap = retryOwnerMap,
        record = retryRecord, quotaLease = retryLease,
    })
    if not retryCleanup then
        check(1629, false, retryCleanupErr)
        return
    end
    local quotaFailOK, quotaFailErr = retryCleanup("process exit")
    local leasePreservedAfterQuotaFailure = retryLease.active == true
        and retryTimerMap[6204] == nil and retryOwnerMap[6204] == nil
    local quotaRetryOK = retryCleanup("orphan retry")
    local quotaRepeatOK = retryCleanup("duplicate retry")
    check(1628,
        quotaFailOK == false and leasePreservedAfterQuotaFailure
        and retryLease.active == false and quotaRetryOK == true and quotaRepeatOK == true
        and quotaReleaseCalls == 2 and retryCancelCalls == 1
        and retryTimerMap[6204] == nil and retryOwnerMap[6204] == nil,
        tostring(quotaFailErr) .. "; quota retry was not idempotent after timer cancellation")
end

local function testKernelEvolution()

    local monitorOk, monitor = pcall(sys.monitor.snapshot)
    check(1264,
        monitorOk and type(monitor) == "table"
        and type(monitor.scheduler) == "table"
        and type(monitor.ipc) == "table"
        and type(monitor.quotas) == "table"
        and type(monitor.processes) == "table",
        not monitorOk and monitor or nil)
    if monitorOk and type(monitor) == "table" then
        check(1272,
            type(monitor.scheduler.queued) == "number"
            and type(monitor.scheduler.totalPromotions) == "number"
            and type(monitor.scheduler.maxObservedWait) == "number")
        check(1276,
            type(monitor.ipc.delivered) == "number"
            and type(monitor.ipc.dropped) == "number"
            and type(monitor.ipc.mailboxPayloadBytes) == "number")
        check(1280,
            type(monitor.quotas.usage) == "table"
            and type(monitor.quotas.limits) == "table"
            and type(monitor.quotas.limits.processes) == "number")
        local auditOK, resourceAudit = pcall(sys.monitor.auditResources)
        check(1634, auditOK and type(resourceAudit) == "table"
            and resourceAudit.ok == true and resourceAudit.errorCount == 0
            and resourceAudit.resources.ok == true and resourceAudit.quotas.ok == true,
            not auditOK and resourceAudit or (resourceAudit and table.concat(
                resourceAudit.resources.errors or {}, "; ")))
        check(1284,
            type(monitor.recentExitCount) == "number"
            and type(monitor.recentFailureCount) == "number"
            and type(monitor.exitHistoryCapacity) == "number")
        local selfRecord
        for _, record in ipairs(monitor.processes) do
            if record.pid == me.pid then selfRecord = record; break end
        end
        check(1292,
            type(selfRecord) == "table" and type(selfRecord.quotaUsage) == "table"
            and type(selfRecord.quotaLimits) == "table"
            and type(selfRecord.readyQueued) == "boolean"
            and type(selfRecord.effectivePriority) == "number"
            and type(selfRecord.readyWaitMs) == "number"
            and type(selfRecord.watchdogHooked) == "boolean"
            and type(selfRecord.watchdogPreemptions) == "number"
            and type(selfRecord.watchdogOverruns) == "number"
            and type(selfRecord.watchdogMaxDeferredHooks) == "number"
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
    check(1310,
        mountsOk and type(rootMount) == "table"
        and rootMount.statsAvailable == true and type(rootMount.stats) == "table"
        and (type(rootMount.stats.capacity) == "number" or rootMount.stats.free ~= nil))
    check(1314,
        mountsOk and type(tmpMount) == "table"
        and tmpMount.statsAvailable == true and type(tmpMount.stats) == "table"
        and type(tmpMount.stats.capacity) == "number"
        and type(tmpMount.stats.used) == "number"
        and type(tmpMount.stats.free) == "number")

    local profileOk, profile = pcall(sys.hal.profile)
    local devicesOk, devices = pcall(sys.hal.list)
    check(1323,
        profileOk and type(profile) == "table" and type(profile.id) == "number"
        and devicesOk and type(devices) == "table")

    local ownsHwDiag = sys.proc.hasCap(me.pid, "hw_diag") == true
    local diagnosePresent = sys.hal and type(sys.hal.diagnose) == "function"
    local deniedProbeOk = false
    if diagnosePresent and not ownsHwDiag then
        local callOk, result = pcall(sys.hal.diagnose, "unknown")
        deniedProbeOk = callOk == false or result == false or result == nil
    end
    check(1334,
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
    check(1347,
        hwmonOk and type(hwmonSnapshot) == "table"
        and type(hwmonSnapshot.devices) == "table"
        and type(hwmonSnapshot.summary) == "table"
        and historyOk and type(hwmonHistory) == "table")

    local ownQuota = sys.proc.quotaStats()
    check(1354,
        type(ownQuota.limits) == "table"
        and type(ownQuota.limits.ipc_payload_bytes) == "number"
        and type(ownQuota.limits.ipc_critical_payload_bytes) == "number"
        and type(ownQuota.limits.ipc_payload_entries) == "number"
        and type(ownQuota.limits.ipc_critical_payload_entries) == "number")

    local pid = me.pid
    local before = sys.proc.quotaStats().usage.ipc_payload_bytes or 0
    local beforeEntries = sys.proc.quotaStats().usage.ipc_payload_entries or 0
    local original = { text = string.rep("x", 256), nested = { value = 1 } }
    local sendOk, sendErr = sys.ipc.send(pid, "nyx-platform-regression.snapshot-copy", original)
    original.text = "sender mutation"
    original.nested.value = 99
    local received = sendOk and sys.ipc.poll("nyx-platform-regression.snapshot-copy") or nil
    local after = sys.proc.quotaStats().usage.ipc_payload_bytes or 0
    local afterEntries = sys.proc.quotaStats().usage.ipc_payload_entries or 0
    check(1371,
        sendOk == true and received ~= nil
        and received.payload.text == string.rep("x", 256)
        and received.payload.nested.value == 1, sendErr)
    check(1375,
        after == before and afterEntries == beforeEntries)

    local invalidOk, invalidErr = sys.ipc.send(pid, "nyx-platform-regression.invalid-payload", function() end)
    check(1379,
        invalidOk == false and type(invalidErr) == "string")
end

local function testUserspaceBinaries()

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

    local ok1, c1, o1 = runBin("/bin/grep.lua", { "-in", "alpha", sample })
    check(1413,
        ok1 == true and c1 == 0 and o1 == "1:Alpha one\n3:gamma alpha\n", o1)

    local ok2, c2, o2 = runBin("/bin/grep.lua", { "-icv", "alpha", sample })
    check(1417, ok2 == true and c2 == 0 and o2 == "2\n", o2)

    local ok3, c3, o3 = runBin("/bin/grep.lua", { "--", "-dash-", sample })
    check(1420, ok3 == true and c3 == 0 and o3 == "-dash-line\n", o3)

    local ok4, c4 = runBin("/bin/grep.lua", { "ZZZZ_NOT_FOUND", sample })
    check(1423, ok4 == false and c4 == 1, c4)

    local ok5, c5, _, e5 = runBin("/bin/grep.lua", { "local", "/sys" })
    check(1426,
        ok5 == false and c5 == 2 and e5:find("Is a directory") ~= nil, e5)

    local ok6, c6, o6, e6 = runBin("/bin/grep.lua", { "beta", TMP_DIR .. "/nope.txt", sample })
    check(1430,
        ok6 == false and c6 == 2 and o6:find("beta TWO") ~= nil and #e6 > 0, "c=" .. tostring(c6))

    local rIn, wIn = sys.io.pipe()
    wIn.write("foo 1\nbar 2\nfoo 3\n")
    wIn.close()
    local ok7, c7, o7 = runBin("/bin/grep.lua", { "foo" }, rIn)
    rIn.close()
    check(1438, ok7 == true and c7 == 0 and o7 == "foo 1\nfoo 3\n", o7)

    local okEd, cEd, _, eEd = runBin("/bin/edit.lua", { "/sys" })
    check(1441,
        okEd == false and cEd == 1 and eEd:find("cannot edit directory") ~= nil, eEd)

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
    check(1518, compileOk,
        #compileErrors > 0 and table.concat(compileErrors, "; ") or (#luaFiles .. " files"))
end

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
    testShellBuiltins()
    testVfsMountIdentity()
    testStorageMountManager()
    testTtyIsolation()
    testWatchdog()
    testWatchdogPolicy()
    testResourceLifecyclePolicies()
    testKernelEvolution()
    testUserspaceBinaries()
end, function(e)
    return tostring(e)
end)

pcall(sys.fs.delete, TMP_DIR)

if not okAll then
    totalFail = totalFail + 1
    out("E:" .. tostring(fatalErr), "e")
end

local elapsed = sys.time.uptime() - tStart
out("-----------------------------------------", "8")
out(string.format("R %.2fs P%d F%d S%d",
    elapsed, totalPass, totalFail, totalSkip), totalFail == 0 and "5" or "e")

if totalFail > 0 then
    out("F:", "e")
    for _, name in ipairs(failedList) do
        out("  - " .. name, "e")
    end
end

if totalSkip > 0 then
    out("S:", "4")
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
