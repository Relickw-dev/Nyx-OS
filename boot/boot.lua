-- /boot/boot.lua | NyxOS Stage-1 Bootloader v0.2.3 (Strict Panic Dump)
local host, luaBase = ...

local KERNEL_PATH = "/boot/kernel.lua"
local PANIC_LOG   = "/var/log/panic.log"
local PANIC_LOG_BACKUP = PANIC_LOG .. ".1"
local PANIC_LOG_MAX_BYTES = 32768
local PANIC_TRACE_MAX_BYTES = 8192
local PANIC_REASON_MAX_BYTES = 2048

local t = host.term
local w, h = t.getSize()
local isColor = t.isColor()
local line = 1

local COL_WHITE = 1
local COL_GRAY  = isColor and 256 or 1
local COL_CYAN  = isColor and 512 or 1
local COL_GREEN = isColor and 8192 or 1
local COL_RED   = isColor and 16384 or 1
local COL_BLACK = 32768

local function bootPrint(tag, msg, tagCol)
    if line > h then
        t.scroll(1)
        line = h
    end
    t.setCursorPos(1, line)
    t.setBackgroundColor(COL_BLACK)
    t.setTextColor(tagCol or COL_CYAN)
    t.write("[" .. tag .. "] ")
    t.setTextColor(COL_WHITE)
    t.write(tostring(msg))
    line = line + 1
end

local function writePanicDump(reason, trace)
    local ok, saved = pcall(function()
        local function pathExists(path)
            local callOk, result = pcall(host.fs.exists, path)
            if not callOk then error("Cannot inspect " .. path .. ": " .. tostring(result), 0) end
            return result == true
        end

        local function pathIsDirectory(path)
            local callOk, result = pcall(host.fs.isDir, path)
            if not callOk then error("Cannot inspect directory " .. path .. ": " .. tostring(result), 0) end
            return result == true
        end

        local function fileSize(path)
            if not pathExists(path) then return 0 end
            if pathIsDirectory(path) then error("Panic log path is a directory: " .. path, 0) end
            if type(host.fs.getSize) ~= "function" then
                error("Filesystem does not provide getSize(); refusing an unbounded panic write", 0)
            end
            local sizeOk, size = pcall(host.fs.getSize, path)
            if not sizeOk or type(size) ~= "number" or size < 0
                or size ~= size or size == math.huge or size == -math.huge then
                error("Cannot verify panic log size for " .. path .. ": " .. tostring(size), 0)
            end
            return math.floor(size)
        end

        local function deleteFile(path)
            if not pathExists(path) then return true end
            if pathIsDirectory(path) then error("Refusing to delete panic log directory: " .. path, 0) end
            local deleteOk, deleteErr = pcall(host.fs.delete, path)
            if not deleteOk then error("Cannot delete " .. path .. ": " .. tostring(deleteErr), 0) end
            if pathExists(path) then error("Filesystem did not remove " .. path, 0) end
            return true
        end

        local function moveFile(source, destination)
            if not pathExists(source) then error("Missing panic log source: " .. source, 0) end
            if pathExists(destination) then error("Panic log destination already exists: " .. destination, 0) end
            local moveOk, moveErr = pcall(host.fs.move, source, destination)
            if not moveOk then error("Cannot move " .. source .. ": " .. tostring(moveErr), 0) end
            if pathExists(source) or not pathExists(destination) then
                error("Filesystem did not complete move " .. source .. " -> " .. destination, 0)
            end
            return true
        end

        local function recoverTemporary(path, temporary)
            if not pathExists(temporary) then return end
            if pathExists(path) then
                deleteFile(temporary)
                return
            end
            local temporarySize = fileSize(temporary)
            if temporarySize ~= PANIC_LOG_MAX_BYTES then
                deleteFile(temporary)
                return
            end
            moveFile(temporary, path)
        end

        -- Keep the newest bounded tail of an oversized legacy log. The source
        -- remains untouched until the temporary copy has been written, closed,
        -- and size-verified. A leftover verified temp is recoverable on reboot.
        local function compactLog(path, temporary)
            local size = fileSize(path)
            if size <= PANIC_LOG_MAX_BYTES then return true end

            deleteFile(temporary)
            local sourceOpenOk, source, sourceErr = pcall(host.fs.open, path, "rb")
            if not sourceOpenOk or not source then
                error("Cannot open oversized panic log: " .. tostring(sourceOpenOk and sourceErr or source), 0)
            end
            if type(source.read) ~= "function" then
                pcall(source.close)
                error("Filesystem handle lacks bounded read() support", 0)
            end

            local useSeek = type(source.seek) == "function"
            local tailBuffer
            if useSeek then
                local seekOk, startPosition, seekErr = pcall(source.seek, "end", -PANIC_LOG_MAX_BYTES)
                if not seekOk or type(startPosition) ~= "number"
                    or startPosition ~= size - PANIC_LOG_MAX_BYTES then
                    pcall(source.close)
                    error("Cannot seek to bounded panic log tail: " .. tostring(seekErr or startPosition), 0)
                end
            else
                -- Compatibility fallback for host filesystems without seek().
                -- Memory remains bounded to PANIC_LOG_MAX_BYTES while streaming
                -- the old file; the source is not modified until verification.
                tailBuffer = ""
                local scanOk, scanErr = pcall(function()
                    while true do
                        local readOk, chunk = pcall(source.read, 1024)
                        if not readOk then error(tostring(chunk), 0) end
                        if chunk == nil or chunk == "" then break end
                        if type(chunk) ~= "string" then error("Invalid panic log read result", 0) end
                        tailBuffer = tailBuffer .. chunk
                        if #tailBuffer > PANIC_LOG_MAX_BYTES then
                            tailBuffer = tailBuffer:sub(-PANIC_LOG_MAX_BYTES)
                        end
                    end
                end)
                if not scanOk then
                    pcall(source.close)
                    error("Cannot scan oversized panic log: " .. tostring(scanErr), 0)
                end
                if #tailBuffer ~= PANIC_LOG_MAX_BYTES then
                    pcall(source.close)
                    error("Could not read the complete bounded panic log tail", 0)
                end
            end

            local destinationOpenOk, destination, destinationErr = pcall(host.fs.open, temporary, "wb")
            if not destinationOpenOk or not destination then
                pcall(source.close)
                error("Cannot create compact panic log: "
                    .. tostring(destinationOpenOk and destinationErr or destination), 0)
            end
            if type(destination.write) ~= "function" then
                pcall(source.close)
                pcall(destination.close)
                error("Filesystem handle lacks write()", 0)
            end

            local copied = 0
            local copyOk, copyErr = pcall(function()
                if not useSeek then
                    for offset = 1, #tailBuffer, 1024 do
                        local chunk = tailBuffer:sub(offset, offset + 1023)
                        local writeOk, writeResult, writeErr = pcall(destination.write, chunk)
                        if not writeOk then error(tostring(writeResult), 0) end
                        if writeResult == false then
                            error(tostring(writeErr or "panic log write rejected"), 0)
                        end
                        copied = copied + #chunk
                    end
                else
                    while copied < PANIC_LOG_MAX_BYTES do
                        local chunkOk, chunk = pcall(source.read,
                            math.min(1024, PANIC_LOG_MAX_BYTES - copied))
                        if not chunkOk then error(tostring(chunk), 0) end
                        if chunk == nil or chunk == "" then break end
                        if type(chunk) ~= "string" then error("Invalid panic log read result", 0) end
                        local remaining = PANIC_LOG_MAX_BYTES - copied
                        if #chunk > remaining then chunk = chunk:sub(1, remaining) end
                        local writeOk, writeResult, writeErr = pcall(destination.write, chunk)
                        if not writeOk then error(tostring(writeResult), 0) end
                        if writeResult == false then
                            error(tostring(writeErr or "panic log write rejected"), 0)
                        end
                        copied = copied + #chunk
                    end
                end
            end)
            local sourceCloseOk, sourceCloseResult, sourceCloseErr = pcall(source.close)
            local destinationCloseOk, destinationCloseResult, destinationCloseErr = pcall(destination.close)
            if not copyOk then error("Cannot compact panic log: " .. tostring(copyErr), 0) end
            if not sourceCloseOk then
                error("Cannot close panic log source: " .. tostring(sourceCloseResult), 0)
            end
            if sourceCloseResult == false then
                error("Cannot close panic log source: " .. tostring(sourceCloseErr or "close rejected"), 0)
            end
            if not destinationCloseOk then
                error("Cannot close compact panic log: " .. tostring(destinationCloseResult), 0)
            end
            if destinationCloseResult == false then
                error("Cannot close compact panic log: " .. tostring(destinationCloseErr or "close rejected"), 0)
            end
            if copied ~= PANIC_LOG_MAX_BYTES
                or fileSize(temporary) ~= PANIC_LOG_MAX_BYTES then
                error("Compact panic log size verification failed", 0)
            end

            deleteFile(path)
            moveFile(temporary, path)
            if fileSize(path) > PANIC_LOG_MAX_BYTES then
                error("Compacted panic log exceeds its byte limit", 0)
            end
            return true
        end

        if not pathExists("/var/log") then
            local mkdirOk, mkdirErr = pcall(host.fs.makeDir, "/var/log")
            if not mkdirOk then error("Cannot create /var/log: " .. tostring(mkdirErr), 0) end
        end
        if not pathIsDirectory("/var/log") then error("/var/log is not a directory", 0) end

        local activeTemporary = PANIC_LOG .. ".compact"
        local backupTemporary = PANIC_LOG_BACKUP .. ".compact"
        recoverTemporary(PANIC_LOG, activeTemporary)
        recoverTemporary(PANIC_LOG_BACKUP, backupTemporary)
        compactLog(PANIC_LOG, activeTemporary)
        compactLog(PANIC_LOG_BACKUP, backupTemporary)

        local reasonText = tostring(reason)
        if #reasonText > PANIC_REASON_MAX_BYTES then
            reasonText = reasonText:sub(1, PANIC_REASON_MAX_BYTES) .. "\n[reason truncated]"
        end

        local traceText = trace and tostring(trace) or nil
        if traceText and #traceText > PANIC_TRACE_MAX_BYTES then
            traceText = traceText:sub(1, PANIC_TRACE_MAX_BYTES) .. "\n[trace truncated]"
        end

        local hostText = tostring(host.hostInfo)
        if #hostText > 512 then hostText = hostText:sub(1, 512) .. "[truncated]" end
        local lines = {
            "========================================",
            "PANIC UTC: " .. tostring(host.os.epoch("utc")),
            "HOST     : " .. hostText,
            "REASON   : " .. reasonText,
        }
        if traceText then lines[#lines + 1] = "TRACE    : " .. traceText end
        local entry = table.concat(lines, "\n") .. "\n"
        if #entry > PANIC_LOG_MAX_BYTES then
            error("Panic entry exceeds the configured byte limit", 0)
        end

        local activeSize = fileSize(PANIC_LOG)
        if activeSize + #entry > PANIC_LOG_MAX_BYTES then
            deleteFile(PANIC_LOG_BACKUP)
            if pathExists(PANIC_LOG) then moveFile(PANIC_LOG, PANIC_LOG_BACKUP) end
            if fileSize(PANIC_LOG_BACKUP) > PANIC_LOG_MAX_BYTES then
                error("Rotated panic backup exceeds its byte limit", 0)
            end
        end

        local openOk, file, openErr = pcall(host.fs.open, PANIC_LOG, "a")
        if not openOk or not file then
            error("Cannot open panic log: " .. tostring(openOk and openErr or file), 0)
        end
        local writeOk, writeResult, writeErr = pcall(file.write, entry)
        local closeOk, closeResult, closeErr = pcall(file.close)
        if not writeOk then error("Cannot write panic log: " .. tostring(writeResult), 0) end
        if writeResult == false then
            error("Cannot write panic log: " .. tostring(writeErr or "write rejected"), 0)
        end
        if not closeOk then error("Cannot close panic log: " .. tostring(closeResult), 0) end
        if closeResult == false then
            error("Cannot close panic log: " .. tostring(closeErr or "close rejected"), 0)
        end

        local finalSize = fileSize(PANIC_LOG)
        if finalSize > PANIC_LOG_MAX_BYTES then
            compactLog(PANIC_LOG, activeTemporary)
            finalSize = fileSize(PANIC_LOG)
        end
        if finalSize > PANIC_LOG_MAX_BYTES then error("Panic log byte limit was exceeded", 0) end
        if fileSize(PANIC_LOG_BACKUP) > PANIC_LOG_MAX_BYTES then
            error("Panic backup byte limit was exceeded", 0)
        end
        return true
    end)
    return ok and saved == true
end

local function kernelPanic(reason, trace)
    local dumped = writePanicDump(reason, trace)

    t.setCursorBlink(false)
    t.setBackgroundColor(isColor and COL_RED or COL_BLACK)
    t.setTextColor(COL_WHITE)
    t.clear()
    t.setCursorPos(1, 1)
    t.write(" === NYXOS KERNEL PANIC ===")

    t.setBackgroundColor(COL_BLACK)
    local y = 3
    local function writeWrapped(str, col)
        t.setTextColor(col or COL_WHITE)
        for segment in (tostring(str) .. "\n"):gmatch("(.-)\n") do
            local idx = 1
            while idx <= #segment do
                if y >= h - 2 then return end
                t.setCursorPos(1, y)
                t.write(segment:sub(idx, idx + w - 1))
                idx = idx + w
                y = y + 1
            end
            if #segment == 0 and y < h - 2 then y = y + 1 end
        end
    end

    writeWrapped("Reason: " .. tostring(reason), COL_RED)
    y = y + 1
    if trace then
        writeWrapped(trace, COL_GRAY)
    end

    t.setCursorPos(1, h - 1)
    t.setTextColor(COL_GRAY)
    t.write(dumped and ("Dump saved: " .. PANIC_LOG) or "Dump failed (disk unavailable)")

    t.setCursorPos(1, h)
    t.setTextColor(COL_WHITE)
    t.write("[R] Reboot   [S] Shutdown")

    while true do
        local ev, p1 = coroutine.yield()
        if ev == "char" then
            local c = p1:lower()
            if c == "r" then host.os.reboot() end
            if c == "s" then host.os.shutdown() end
        end
    end
end

-- Initializare ecran boot
t.setBackgroundColor(COL_BLACK)
t.setTextColor(COL_WHITE)
t.setCursorBlink(false)
t.clear()

bootPrint("BOOT", "NyxOS Stage-1 Bootloader v0.2.3 (Strict Panic Dump)", COL_CYAN)
bootPrint("HOST", host.hostInfo, COL_GRAY)

local hwKind = host.turtle and "Turtle"
    or (host.pocket and "Pocket"
    or (isColor and "Advanced Computer" or "Standard Computer"))
bootPrint("HW  ", string.format("%s | ID:%d | %dx%d", hwKind, host.os.getComputerID(), w, h), COL_GRAY)

local existsOk, kernelExists = pcall(host.fs.exists, KERNEL_PATH)
if not existsOk then
    kernelPanic("Cannot inspect kernel path: " .. KERNEL_PATH, tostring(kernelExists))
end
if kernelExists ~= true then
    kernelPanic("Kernel binary not found: " .. KERNEL_PATH)
end

local openOk, kf, openErr = pcall(host.fs.open, KERNEL_PATH, "r")
if not openOk then
    kernelPanic("Cannot open kernel: " .. KERNEL_PATH, tostring(kf))
end
if not kf then
    kernelPanic("Cannot open kernel: " .. KERNEL_PATH, tostring(openErr))
end
local readOk, kSrc, readErr = pcall(kf.readAll)
local closeOk, closeErr = pcall(kf.close)
if not readOk then
    local detail = tostring(kSrc)
    if not closeOk then detail = detail .. "; close failed: " .. tostring(closeErr) end
    kernelPanic("Cannot read kernel: " .. KERNEL_PATH, detail)
end
if not closeOk then
    kernelPanic("Cannot close kernel: " .. KERNEL_PATH, tostring(closeErr))
end
if type(kSrc) ~= "string" then
    kernelPanic("Kernel read returned invalid data: " .. KERNEL_PATH, tostring(readErr))
end

bootPrint("LOAD", "Compiling " .. KERNEL_PATH .. " (" .. #kSrc .. " bytes)...", COL_CYAN)

local kEnv = {}
for k, v in pairs(luaBase) do kEnv[k] = v end
kEnv._G = kEnv
kEnv._HOST = host.hostInfo

local kernelMain, loadErr = luaBase.load(kSrc, "@" .. KERNEL_PATH, "t", kEnv)
if not kernelMain then
    kernelPanic("Kernel syntax error", loadErr)
end

bootPrint("OK  ", "Transferring control to Microkernel...", COL_GREEN)

local ok, panicErr = xpcall(function()
    kernelMain(host, luaBase, bootPrint)
end, function(e)
    if type(host.traceback) == "function" then
        return host.traceback(tostring(e), 2)
    end
    return tostring(e)
end)

if not ok then
    kernelPanic("Unhandled kernel exception", panicErr)
end

host.os.shutdown()
