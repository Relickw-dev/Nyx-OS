-- /sys/modules/shell/builtin_runner.lua | Isolated NyxOS shell pipeline stage.
local sys = ...
local runnerArgs = { select(2, ...) }
local commandName = runnerArgs[1]
local hasStdin = runnerArgs[2]

if type(commandName) ~= "string" or #commandName == 0 then
    sys.io.err("shell builtin runner: missing command")
    sys.proc.exit(127)
end
if hasStdin ~= "0" and hasStdin ~= "1" then
    sys.io.err("shell builtin runner: invalid stdin mode")
    sys.proc.exit(2)
end

local libraryOK, builtinLibrary = pcall(sys.lib.require, "shell_builtins")
if not libraryOK or type(builtinLibrary) ~= "table" then
    sys.io.err("shell builtin runner: cannot load builtin library: " .. tostring(builtinLibrary))
    sys.proc.exit(1)
end

local command = builtinLibrary.commands and builtinLibrary.commands[commandName]
if type(command) ~= "function" then
    sys.io.err("shell builtin runner: unknown builtin '" .. commandName .. "'")
    sys.proc.exit(127)
end

local args = { commandName }
for i = 3, #runnerArgs do
    args[#args + 1] = runnerArgs[i]
end

local stdin = nil
if hasStdin == "1" then
    stdin = {
        read = function(count) return sys.io.read(count) end,
        readLine = function(timeout) return sys.io.readLine(timeout) end,
        readAll = function() return sys.io.readAll() end,
    }
end

local stdout = {
    write = function(value, color) return sys.io.write(value, color) end,
    writeLine = function(value, color) return sys.io.writeLine(value, color) end,
}
setmetatable(stdout, {
    __index = function(_, key)
        if key == "isTTY" then return sys.io.isTTY() end
        return nil
    end,
})

local ttyId = sys.proc.self().tty or 1
local ctx = {
    stdin = stdin,
    stdout = stdout,
    stderr = {
        writeLine = function(value) return sys.io.err(value) end,
    },
    tty = sys.registry.get("tty"),
    ttyId = ttyId,
    out = function(value, color) return stdout.writeLine(value, color) end,
    err = function(message) return sys.io.err("err: " .. tostring(message)) end,
}

local commandResult
local ok, runErr = xpcall(function()
    commandResult = command(sys, args, ctx)
end, function(err)
    return tostring(err)
end)

if not ok then
    sys.io.err("err: Runtime: " .. tostring(runErr))
    sys.proc.exit(1)
end

sys.proc.exit(commandResult == false and 1 or 0)
