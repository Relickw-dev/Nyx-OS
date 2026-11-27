-- /startup.lua | NyxOS Stage-0 Boot Sector (TLCO / UnBIOS)
-- Compatibil cu CC:Tweaked (MC 1.21.1 / StoneBlock 4) si CraftOS-PC.

if _HOST and _HOST:find("NyxOS%-UnBIOS") then return end

local STAGE1_PATH = "/boot/boot.lua"

if not fs.exists(STAGE1_PATH) then
    printError("[BOOT] Lipseste " .. STAGE1_PATH .. ". Ramane in CraftOS.")
    return
end

local f = fs.open(STAGE1_PATH, "r")
local stage1Src = f and f.readAll() or nil
if f then f.close() end

if not stage1Src then
    printError("[BOOT] Nu se poate citi " .. STAGE1_PATH)
    return
end

-- Capturam tabela reala de coduri de taste a host-ului (CraftOS-PC / CC:Tweaked)
local hostKeys = {}
if type(_G.keys) == "table" then
    for k, v in pairs(_G.keys) do
        if type(v) == "number" then
            hostKeys[k] = v
        end
    end
end
local f12Code = hostKeys.f12 or 301

-- Fereastra scurta de Recovery (F12)
local nativeTerm = term.native()
nativeTerm.setBackgroundColor(colors.black)
nativeTerm.setTextColor(colors.lightGray)
nativeTerm.clear()
nativeTerm.setCursorPos(1, 1)
nativeTerm.write("NyxOS Stage-0 | Apasa F12 pentru CraftOS Recovery...")

local timer = os.startTimer(0.4)
while true do
    local ev, p1 = os.pullEventRaw()
    if ev == "key" and p1 == f12Code then
        os.cancelTimer(timer)
        nativeTerm.setCursorPos(1, 2)
        nativeTerm.setTextColor(colors.yellow)
        nativeTerm.write("Recovery activat. Revenire in CraftOS...")
        nativeTerm.setCursorPos(1, 4)
        nativeTerm.setTextColor(colors.white)
        return
    elseif ev == "timer" and p1 == timer then
        break
    end
end

-- Salvam referinte curate catre primitivele native ale host-ului
local nativeShutdown = os.shutdown
local nativeReboot = os.reboot
local nativeError = _G.error
local nativeLoad = _G.load
local nativeTraceback = (type(_G.debug) == "table") and _G.debug.traceback or nil
-- Debug hooks are used internally by NyxOS for bounded process time slices.
-- Keep these primitives in the private host table; never expose `debug` to apps.
local nativeDebugSetHook = (type(_G.debug) == "table") and _G.debug.sethook or nil
local nativeDebugGetInfo = (type(_G.debug) == "table") and _G.debug.getinfo or nil

for _, m in ipairs({ "nativePaletteColor", "nativePaletteColour", "screenshot" }) do
    if _G.term[m] and not nativeTerm[m] then
        nativeTerm[m] = _G.term[m]
    end
end

-- Capturam doar primitivele native/asincrone HTTP (get/post/checkURL/websocket din bios.lua depind de _G.os.pullEvent)
local hostHttp = nil
if type(_G.http) == "table" then
    hostHttp = {
        request        = _G.http.request,
        checkURLAsync  = _G.http.checkURLAsync,
        websocketAsync = _G.http.websocketAsync,
        addListener    = _G.http.addListener,
        removeListener = _G.http.removeListener,
    }
end

-- Capturam primitivele native Turtle (wrapper-ele din rom/apis/turtle pot depinde de _G.os.pullEvent)
local hostTurtle = nil
if type(_G.turtle) == "table" then
    hostTurtle = {}
    if type(_G.turtle.native) == "table" then
        for k, v in pairs(_G.turtle.native) do
            if type(v) == "function" then
                hostTurtle[k] = v
            end
        end
    end
    for k, v in pairs(_G.turtle) do
        if k ~= "native" and hostTurtle[k] == nil and type(v) == "function" then
            hostTurtle[k] = v
        end
    end
end

local host = {
    hostInfo = (_HOST or "ComputerCraft") .. " (NyxOS-UnBIOS)",
    version = _VERSION or "Lua 5.2",
    traceback = nativeTraceback,
    debugSetHook = nativeDebugSetHook,
    debugGetInfo = nativeDebugGetInfo,
    keys = hostKeys,
    term = nativeTerm,
    fs = _G.fs,
    peripheral = _G.peripheral,
    redstone = _G.redstone or _G.rs,
    turtle = hostTurtle,
    pocket = _G.pocket,
    http = hostHttp,
    periphemu = _G.periphemu,
    os = {
        clock = os.clock,
        epoch = os.epoch,
        day = os.day,
        time = os.time,
        date = os.date,
        startTimer = os.startTimer,
        cancelTimer = os.cancelTimer,
        setAlarm = os.setAlarm,
        cancelAlarm = os.cancelAlarm,
        queueEvent = os.queueEvent,
        getComputerID = os.getComputerID,
        getComputerLabel = os.getComputerLabel,
        setComputerLabel = os.setComputerLabel,
        shutdown = nativeShutdown,
        reboot = nativeReboot,
    },
}

-- Polyfill sigur pentru table.pack / table.unpack (Lua 5.1 & 5.2)
local safeTable = {}
for k, v in pairs(table) do safeTable[k] = v end
if not safeTable.pack then
    safeTable.pack = function(...) return { n = select("#", ...), ... } end
end
if not safeTable.unpack then
    safeTable.unpack = _G.unpack
end

local luaBase = {
    _VERSION = _VERSION,
    assert = assert, error = nativeError, ipairs = ipairs, next = next,
    pairs = pairs, pcall = pcall, xpcall = xpcall, rawequal = rawequal,
    rawget = rawget, rawlen = rawlen, rawset = rawset, select = select,
    getmetatable = getmetatable, setmetatable = setmetatable,
    tonumber = tonumber, tostring = tostring, type = type, load = nativeLoad,
    coroutine = coroutine, string = string, table = safeTable, math = math,
    bit32 = bit32, utf8 = utf8,
}

local stage1Env = {}
for k, v in pairs(luaBase) do stage1Env[k] = v end
stage1Env._G = stage1Env
stage1Env._HOST = host.hostInfo

local stage1Fn, compileErr = nativeLoad(stage1Src, "@" .. STAGE1_PATH, "t", stage1Env)
if not stage1Fn then
    nativeTerm.setCursorPos(1, 2)
    nativeTerm.setTextColor(colors.red)
    nativeTerm.write("Eroare sintaxa Stage-1:")
    nativeTerm.setCursorPos(1, 3)
    printError(compileErr)
    return
end

-- TLCO Trampoline sigur: pastram _G.term intact pana la os.shutdown din bios.lua
local keptGlobals = {
    _G = true, _VERSION = true, assert = true, error = true, ipairs = true,
    next = true, pairs = true, pcall = true, xpcall = true, rawequal = true,
    rawget = true, rawlen = true, rawset = true, select = true,
    getmetatable = true, setmetatable = true, tonumber = true, tostring = true,
    type = true, load = true, coroutine = true, string = true, table = true,
    math = true, bit32 = true, utf8 = true,
}

local function tlcoAbort()
    nativeError("", 0)
end

_G.printError = function() end
_G.print = function() end
_G.write = function() end
_G.os.pullEventRaw = tlcoAbort
_G.os.pullEvent = tlcoAbort
_G.os.run = tlcoAbort

_G.os.shutdown = function()
    local toDelete = {}
    for k in pairs(_G) do
        if not keptGlobals[k] then
            toDelete[#toDelete + 1] = k
        end
    end
    for i = 1, #toDelete do
        _G[toDelete[i]] = nil
    end

    _G._HOST = host.hostInfo
    return stage1Fn(host, luaBase)
end

host.os.queueEvent("nyxos_tlco_boot")
