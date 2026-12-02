-- /lib/shell_builtins.lua | Shared NyxOS shell builtin implementations.


local commands = {}
local lookupCommand

local shellNativeCommands = {
    keytest = true,
    history = true,
    jobs = true,
    fg = true,
    bg = true,
    wait = true,
    sudo = true,
}

local IO_CHUNK_BYTES = 8192
local MAX_PRINTF_OUTPUT_BYTES = 65536

local function closeFileHandle(handle)

    local closeOK, result, detail = pcall(function()
        local close = handle.close
        if type(close) ~= "function" then error("File handle has no close() method") end
        return close()
    end)
    if not closeOK then return false, tostring(result) end
    if result == false then return false, tostring(detail or "Close failed") end
    return true
end

local function copyStream(reader, writer)
    local result = {
        bytes = 0,
        lastByte = nil,
        readError = nil,
        writeError = nil,
    }

    while true do
        local readOK, chunk, readErr = pcall(function()
            local read = reader.read
            if type(read) ~= "function" then error("Input stream has no read() method") end
            return read(IO_CHUNK_BYTES)
        end)
        if not readOK then
            result.readError = tostring(chunk)
            break
        end
        if chunk == nil then
            if readErr ~= nil then result.readError = tostring(readErr) end
            break
        end
        if chunk == "" then break end
        if type(chunk) ~= "string" then
            result.readError = "read() returned " .. type(chunk) .. " instead of a string"
            break
        end

        local writeCallOK, accepted, writeErr = pcall(function()
            local write = writer.write
            if type(write) ~= "function" then error("Output stream has no write() method") end
            return write(chunk, "0")
        end)
        if not writeCallOK then
            result.writeError = tostring(accepted)
            break
        end

        if accepted == false or (accepted == nil and writeErr ~= nil) then
            if writeErr ~= "Broken pipe" then
                result.writeError = tostring(writeErr or "Write failed")
            end
            break
        end

        result.bytes = result.bytes + #chunk
        result.lastByte = chunk:sub(-1)
    end

    return result
end

local function reportCopyErrors(ctx, result, closeOK, closeErr)
    if result.readError then ctx.err("Read error: " .. result.readError) end
    if result.writeError then ctx.err("Write error: " .. result.writeError) end
    if not closeOK then ctx.err("Close error: " .. tostring(closeErr)) end

    if ctx.stdout and ctx.stdout.isTTY and result.bytes > 0 and result.lastByte ~= "\n" then
        pcall(ctx.out, "")
    end
end

local function copyFileToStdout(handle, ctx)
    local result = copyStream(handle, ctx.stdout)
    local closeOK, closeErr = closeFileHandle(handle)
    reportCopyErrors(ctx, result, closeOK, closeErr)
    return result, closeOK
end

commands.clear = function(sys, args, ctx)
    if ctx.tty then
        local ok, err = ctx.tty.clear(ctx.ttyId)
        if ok == false then ctx.err(err or "Cannot clear terminal") end
    end
end

local function writeRaw(ctx, value)
    local stdout = ctx.stdout
    if type(stdout) ~= "table" or type(stdout.write) ~= "function" then
        ctx.err("Output stream does not support write()")
        return false
    end
    local callOK, accepted, detail = pcall(stdout.write, value, "0")
    if not callOK then
        ctx.err("Write error: " .. tostring(accepted))
        return false
    end
    if accepted == false or (accepted == nil and detail ~= nil) then
        if detail ~= "Broken pipe" then
            ctx.err("Write error: " .. tostring(detail or "write failed"))
        end
        return false
    end
    return true
end

commands.echo = function(sys, args, ctx)
    local first = 2
    local newline = true
    if args[first] == "-n" then
        newline = false
        first = first + 1
    elseif args[first] == "--" then
        first = first + 1
    end
    local parts = {}
    for i = first, #args do parts[#parts + 1] = tostring(args[i]) end
    local output = table.concat(parts, " ") .. (newline and "\n" or "")
    return writeRaw(ctx, output)
end

local function validatePrintfFormat(format)
    if type(format) ~= "string" then return false, "format must be a string" end
    if #format > 512 then return false, "format exceeds 512 bytes" end

    local i, estimated = 1, 0
    while i <= #format do
        if format:sub(i, i) ~= "%" then
            estimated = estimated + 1
            i = i + 1
        elseif format:sub(i + 1, i + 1) == "%" then
            estimated = estimated + 1
            i = i + 2
        else
            i = i + 1
            while i <= #format and format:sub(i, i):match("[-+ #0]") do i = i + 1 end

            local widthStart = i
            while i <= #format and format:sub(i, i):match("%d") do i = i + 1 end
            local width = widthStart < i and tonumber(format:sub(widthStart, i - 1)) or 0
            if not width or width > 4096 then
                return false, "field width must not exceed 4096"
            end

            local precision = nil
            if format:sub(i, i) == "." then
                i = i + 1
                local precisionStart = i
                while i <= #format and format:sub(i, i):match("%d") do i = i + 1 end
                precision = precisionStart < i and tonumber(format:sub(precisionStart, i - 1)) or 0
                if not precision or precision > 1024 then
                    return false, "precision must not exceed 1024"
                end
            end

            local conversion = format:sub(i, i)
            if conversion == "" or not conversion:match("^[sdiufFeEgGxXoqc]$") then
                return false, "unsupported or incomplete format conversion"
            end
            i = i + 1

            estimated = estimated + math.max(width, (precision or 0) + 64, 64)
            if estimated > MAX_PRINTF_OUTPUT_BYTES then
                return false, "formatted output may exceed 65536 bytes"
            end
        end
        if estimated > MAX_PRINTF_OUTPUT_BYTES then
            return false, "formatted output may exceed 65536 bytes"
        end
    end
    return true
end

local function renderPrintf(format, values)
    local output = {}
    local argIndex = 1
    local i = 1

    while i <= #format do
        local char = format:sub(i, i)
        if char ~= "%" then
            output[#output + 1] = char
            i = i + 1
        elseif format:sub(i + 1, i + 1) == "%" then
            output[#output + 1] = "%"
            i = i + 2
        else
            local specStart = i
            i = i + 1
            while i <= #format and format:sub(i, i):match("[-+ #0]") do i = i + 1 end
            while i <= #format and format:sub(i, i):match("%d") do i = i + 1 end
            if format:sub(i, i) == "." then
                i = i + 1
                while i <= #format and format:sub(i, i):match("%d") do i = i + 1 end
            end
            local conversion = format:sub(i, i)
            local spec = format:sub(specStart, i)
            i = i + 1

            local value = values[argIndex]
            if value == nil then return nil, "not enough arguments for format string" end
            argIndex = argIndex + 1

            if conversion == "s" or conversion == "q" then
                value = tostring(value)
            elseif conversion == "c" then
                value = tonumber(value)
                if not value or value % 1 ~= 0 or value < 0 or value > 255 then
                    return nil, "%c requires an integer from 0 to 255"
                end
            elseif conversion:match("^[diuoxX]$") then
                value = tonumber(value)
                if not value or value ~= value or value == math.huge or value == -math.huge
                    or value % 1 ~= 0 then
                    return nil, "integer conversion requires a finite integer argument"
                end
            else
                value = tonumber(value)
                if not value or value ~= value or value == math.huge or value == -math.huge then
                    return nil, "floating-point conversion requires a finite numeric argument"
                end
            end

            local callOK, formatted = pcall(string.format, spec, value)
            if not callOK then return nil, tostring(formatted) end
            output[#output + 1] = formatted
        end
    end

    if argIndex <= #values then
        return nil, "too many arguments for format string"
    end

    local rendered = table.concat(output)
    if #rendered > MAX_PRINTF_OUTPUT_BYTES then
        return nil, "formatted output exceeds 65536 bytes"
    end
    return rendered
end

commands.printf = function(sys, args, ctx)
    local format = args[2]
    if format == nil then
        ctx.err("Usage: printf <format> [args...]")
        return false
    end

    local valid, formatErr = validatePrintfFormat(format)
    if not valid then
        ctx.err("printf: " .. tostring(formatErr))
        return false
    end

    local values = {}
    for i = 3, #args do values[#values + 1] = args[i] end
    local output, renderErr = renderPrintf(format, values)
    if output == nil then
        ctx.err("printf: " .. tostring(renderErr))
        return false
    end
    return writeRaw(ctx, output)
end

commands.uname = function(sys, args, ctx)
    ctx.out(sys.version, "9")
end

commands.uptime = function(sys, args, ctx)
    ctx.out(string.format("up %.2f s", sys.time.uptime()))
end

commands.pwd = function(sys, args, ctx)
    ctx.out(sys.proc.getCwd())
end

commands.cd = function(sys, args, ctx)
    local ok, res = sys.proc.setCwd(args[2] or "/")
    if not ok then ctx.err(res) end
end

commands.ls = function(sys, args, ctx)
    local target = args[2] or "."
    local items, lerr = sys.fs.list(target)
    if not items then return ctx.err(lerr or "Cannot list") end
    local base = sys.fs.resolve(target)
    for _, name in ipairs(items) do
        local full = (base == "/") and ("/" .. name) or (base .. "/" .. name)
        if sys.fs.isDir(full) then ctx.out(name .. "/", "3") else ctx.out(name, "0") end
    end
end

commands.cat = function(sys, args, ctx)
    if not args[2] then
        if ctx.stdin and type(ctx.stdin.read) == "function" then
            local result = copyStream(ctx.stdin, ctx.stdout)
            reportCopyErrors(ctx, result, true, nil)
            return
        end
        if ctx.stdin and type(ctx.stdin.readLine) == "function" then
            while true do
                local readOK, line = pcall(function() return ctx.stdin.readLine() end)
                if not readOK then
                    ctx.err("Read error: " .. tostring(line))
                    return
                end
                if line == nil then break end
                local writeOK, accepted, writeErr = pcall(function()
                    return ctx.stdout.write(tostring(line) .. "\n", "0")
                end)
                if not writeOK then return ctx.err("Write error: " .. tostring(accepted)) end
                if accepted == false or (accepted == nil and writeErr ~= nil) then
                    if writeErr ~= "Broken pipe" then ctx.err("Write error: " .. tostring(writeErr or "Write failed")) end
                    return
                end
            end
            return
        end
        return ctx.err("Usage: cat <path>")
    end

    local openOK, handle, openErr = pcall(sys.fs.open, args[2], "r")
    if not openOK then return ctx.err("Open error: " .. tostring(handle)) end
    if not handle then return ctx.err(openErr or "Cannot open") end

    copyFileToStdout(handle, ctx)
end

commands.mkdir = function(sys, args, ctx)
    if not args[2] then return ctx.err("Usage: mkdir <dir>") end
    local ok, err = sys.fs.makeDir(args[2])
    if not ok then ctx.err(err or "Failed") end
end

commands.rm = function(sys, args, ctx)
    local recursive = false
    local paths = {}
    local parseOptions = true

    for i = 2, #args do
        local arg = args[i]
        if parseOptions and arg == "--" then
            parseOptions = false
        elseif parseOptions and (arg == "-r" or arg == "-R" or arg == "--recursive") then
            recursive = true
        elseif parseOptions and arg:sub(1, 1) == "-" then
            ctx.err("Usage: rm [-r|-R|--recursive] [--] <path...>")
            return false
        else
            paths[#paths + 1] = arg
        end
    end

    if #paths == 0 then
        ctx.err("Usage: rm [-r|-R|--recursive] [--] <path...>")
        return false
    end

    local hadError = false
    for _, path in ipairs(paths) do
        local resolveOK, resolved = pcall(sys.fs.resolve, path)
        if not resolveOK or type(resolved) ~= "string" then
            ctx.err("rm: " .. tostring(path) .. ": cannot resolve path: " .. tostring(resolved))
            hadError = true
        elseif resolved == "/" then
            ctx.err("rm: refusing to remove the VFS root")
            hadError = true
        else
            local dirOK, isDirectory = pcall(sys.fs.isDir, resolved)
            if not dirOK then
                ctx.err("rm: " .. resolved .. ": cannot inspect path: " .. tostring(isDirectory))
                hadError = true
            elseif isDirectory and not recursive then
                ctx.err("rm: " .. resolved .. ": is a directory (use -r)")
                hadError = true
            else
                local deleteOK, removed, deleteErr = pcall(sys.fs.delete, resolved)
                if not deleteOK or removed ~= true then
                    ctx.err("rm: " .. resolved .. ": "
                        .. tostring(deleteOK and (deleteErr or "removal failed") or removed))
                    hadError = true
                end
            end
        end
    end
    return not hadError
end

commands.write = function(sys, args, ctx)
    if not args[2] then return ctx.err("Usage: write <path> <text>") end
    local h, openErr = sys.fs.open(args[2], "w")
    if not h then return ctx.err(openErr or "Cannot write") end

    local writeOK, writeErr = pcall(function()
        h.write(table.concat(args, " ", 3) .. "\n")
    end)
    local closeOK, closeErr = closeFileHandle(h)
    if not writeOK then
        ctx.err(tostring(writeErr))
    end
    if not closeOK then
        ctx.err("Close error: " .. tostring(closeErr))
    end
end

commands.mount = function(sys, args, ctx)
    for _, mount in ipairs(sys.fs.mounts()) do
        ctx.out(string.format("%-10s on %s", mount.fstype, mount.path))
    end
end

commands.ps = function(sys, args, ctx)
    ctx.out("PID PRI  STATE    CPUms NAME", "9")
    for _, process in ipairs(sys.proc.list()) do
        ctx.out(string.format("%-3d %-4s %-8s %-5d %s",
            process.pid, process.prioName, process.state, process.cpuMs, process.name))
    end
end

commands.kill = function(sys, args, ctx)
    local signal = sys.signals.SIGTERM
    local pidArg = args[2]
    if args[2] and args[2]:sub(1, 1) == "-" then
        local flag = args[2]:sub(2):upper()
        local signalMap = {
            ["9"] = sys.signals.SIGKILL, KILL = sys.signals.SIGKILL, SIGKILL = sys.signals.SIGKILL,
            ["2"] = sys.signals.SIGINT, INT = sys.signals.SIGINT, SIGINT = sys.signals.SIGINT,
            ["15"] = sys.signals.SIGTERM, TERM = sys.signals.SIGTERM, SIGTERM = sys.signals.SIGTERM,
            ["18"] = sys.signals.SIGCONT, CONT = sys.signals.SIGCONT, SIGCONT = sys.signals.SIGCONT,
            ["19"] = sys.signals.SIGSTOP, STOP = sys.signals.SIGSTOP, SIGSTOP = sys.signals.SIGSTOP,
        }
        signal = signalMap[flag]
        if not signal then return ctx.err("Unknown signal: " .. args[2]) end
        pidArg = args[3]
    end

    local pid = tonumber(pidArg)
    if not pid then return ctx.err("Usage: kill [-9|-TERM|-STOP|-CONT] <pid>") end
    local ok, err = sys.proc.signal(pid, signal)
    if not ok then
        ctx.err(err)
    else
        ctx.out("Signal " .. signal .. " -> PID " .. pid, "4")
    end
end

commands.dmesg = function(sys, args, ctx)
    local logs = sys.log.read()
    local count = tonumber(args[2]) or 15
    local start = math.max(1, #logs - count + 1)
    for i = start, #logs do ctx.out(logs[i], "8") end
end

commands.stats = function(sys, args, ctx)
    local openOK, handle, openErr = pcall(sys.fs.open, "/proc/stats", "r")
    if not openOK then return ctx.err("Open error: " .. tostring(handle)) end
    if not handle then return ctx.err(openErr or "Cannot read /proc/stats") end
    copyFileToStdout(handle, ctx)
end

commands.locks = function(sys, args, ctx)
    local locks = sys.lock.list()
    if #locks == 0 then return ctx.out("(niciun lock activ)", "8") end
    ctx.out("LOCK            OWNER WAITING", "9")
    for _, lock in ipairs(locks) do
        ctx.out(string.format("%-15s %-5s %d",
            lock.name, tostring(lock.owner or "-"), lock.waiting))
    end
end

commands.libs = function(sys, args, ctx)
    local libraries = sys.lib.list()
    if #libraries == 0 then return ctx.out("(nicio librarie /lib incarcata inca)", "8") end
    ctx.out("Librarii partajate in cache:", "9")
    for _, name in ipairs(libraries) do ctx.out("  " .. name) end
end

lookupCommand = function(sys, name)
    if type(name) ~= "string" or name == "" then return nil, "invalid command name" end
    if commands[name] then return "builtin", nil end
    if shellNativeCommands[name] then return "shell", nil end

    local hasPath = name:find("/", 1, true) ~= nil
        or name:find("\\", 1, true) ~= nil
        or name:find("..", 1, true) ~= nil
    if hasPath then
        local resolveOK, resolved = pcall(sys.fs.resolve, name)
        if not resolveOK or type(resolved) ~= "string" then
            return nil, "cannot resolve path"
        end
        local existsOK, exists = pcall(sys.fs.exists, resolved)
        local dirOK, isDir = pcall(sys.fs.isDir, resolved)
        if existsOK and exists and dirOK and not isDir then return "path", resolved end
        return nil, "not found"
    end

    local path = "/bin/" .. name .. ".lua"
    local existsOK, exists = pcall(sys.fs.exists, path)
    local dirOK, isDir = pcall(sys.fs.isDir, path)
    if existsOK and exists and dirOK and not isDir then return "binary", path end

    local resolveOK, resolved = pcall(sys.fs.resolve, name)
    if resolveOK and type(resolved) == "string" then
        local localExistsOK, localExists = pcall(sys.fs.exists, resolved)
        local localDirOK, localIsDir = pcall(sys.fs.isDir, resolved)
        if localExistsOK and localExists and localDirOK and not localIsDir then
            return "path", resolved
        end
    end
    return nil, "not found"
end


commands.type = function(sys, args, ctx)
    if #args < 2 then
        ctx.err("Usage: type <command...>")
        return false
    end
    local allFound = true
    for i = 2, #args do
        local kind, detail = lookupCommand(sys, args[i])
        if kind == "builtin" then
            ctx.out(args[i] .. " is a shared shell builtin")
        elseif kind == "shell" then
            ctx.out(args[i] .. " is a shell-session command")
        elseif kind == "binary" then
            ctx.out(args[i] .. " is an external NyxOS binary (" .. detail .. ")")
        elseif kind == "path" then
            ctx.out(args[i] .. " resolves to " .. detail)
        else
            ctx.err("type: " .. args[i] .. ": not found")
            allFound = false
        end
    end
    return allFound
end

commands.mod = function(sys, args, ctx)
    ctx.out("Servicii inregistrate in kernel:", "9")
    for _, service in ipairs(sys.registry.list()) do
        ctx.out(string.format("  %-14s (owner PID %d)", service.name, service.owner))
    end
end

commands.svc = function(sys, args, ctx)
    local sub = args[2] or "list"
    if sub == "list" then
        local ok, result = sys.ipc.call("supervisor", "list")
        if not ok then return ctx.err(result or "Supervisor unavailable") end
        ctx.out("SERVICE      STATUS     HEALTH    PID  R UP    NEXT", "9")
        for _, service in ipairs(result) do
            ctx.out(string.format("%-12.12s %-10.10s %-9.9s %-4s %d %.1fs %s",
                service.name, service.status, service.health or "?", tostring(service.pid or "-"),
                service.restarts or 0, service.uptime or 0,
                service.nextRestartIn and string.format("%.1fs", service.nextRestartIn) or "-"))
        end
    elseif sub == "start" or sub == "stop" or sub == "restart" then
        if not args[3] then return ctx.err("Usage: svc " .. sub .. " <name>") end
        local ok, result = sys.ipc.call("supervisor", sub, args[3])
        if not ok then
            ctx.err(result or "Failed")
        else
            ctx.out("svc " .. sub .. " " .. args[3] .. ": OK", "5")
        end
    else
        ctx.err("Unknown subcommand: " .. sub)
    end
end

commands.hw = function(sys, args, ctx)
    local sub = args[2] or "list"
    if sub == "list" then
        local profile = sys.hal.profile()
        ctx.out(string.format("ID:%d Color:%s Turtle:%s Emu:%s",
            profile.id, tostring(profile.isColor), tostring(profile.isTurtle), tostring(profile.isEmulator)), "9")
        local devices = sys.hal.list()
        if #devices == 0 then
            ctx.out("  (niciun periferic detectat)")
        else
            for _, device in ipairs(devices) do
                local owner = device.owner and (" PID:" .. device.owner) or ""
                ctx.out(string.format("  %-12s %-12s [%s]%s",
                    device.name, device.type, device.category, owner))
            end
        end
    elseif sub == "inspect" and args[3] then
        local device = sys.hal.inspect(args[3])
        if not device then return ctx.err("Device not found: " .. args[3]) end
        ctx.out(device.name .. " (" .. device.type .. " / " .. device.category .. "):", "9")
        ctx.out("  " .. table.concat(device.methods, ", "), "8")
    else
        ctx.err("Usage: hw [list | inspect <name>]")
    end
end

commands.crash = function(sys, args, ctx)
    error("Simulated shell crash (PID 1 will respawn this shell!)")
end

commands.reboot = function(sys, args, ctx)
    sys.power.reboot()
end

commands.shutdown = function(sys, args, ctx)
    sys.power.shutdown()
end

local capabilities = {
    cat = { log_read = true, proc_inspect = true, monitor_read = true },
    mkdir = { fs_sys = true },
    rm = { fs_sys = true },
    write = { fs_sys = true },
    ps = { proc_inspect = true },
    kill = { signal = true },
    dmesg = { log_read = true },
    stats = { monitor_read = true },
    hw = { monitor_read = true },
    svc = { signal = true },
    reboot = { power = true },
    shutdown = { power = true },
}

return {
    commands = commands,
    capabilities = capabilities,
    shellNativeCommands = shellNativeCommands,
    lookupCommand = lookupCommand,
}
