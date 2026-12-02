-- /boot/boot.lua | NyxOS Stage-1 Bootloader
-- NYXOS-FILE id=stage1 kind=stage1 abi=2 build=nyxos-0.5.23
local host, luaBase = ...

local KERNEL_PATH              = "/boot/kernel.lua"
local EXPECTED_PRODUCT         = "NyxOS"
local EXPECTED_BUILD_ID        = "nyxos-0.5.23"
local EXPECTED_STAGE1_VERSION  = "0.2.5"
local EXPECTED_KERNEL_VERSION  = "NyxOS 0.5.23"
local EXPECTED_STAGE1_ABI      = 2
local EXPECTED_KERNEL_ABI      = 3
local EXPECTED_COMPONENT_ABI   = 2
local MAX_KERNEL_SOURCE_BYTES  = 192 * 1024
local SOURCE_READ_CHUNK_BYTES  = 4096
local COMPACT_CHUNK_BYTES      = 4096
local PANIC_LOG                = "/var/log/panic.log"
local PANIC_LOG_BACKUP         = PANIC_LOG .. ".1"
local PANIC_LOG_MAX_BYTES      = 32768
local PANIC_TRACE_MAX_BYTES    = 8192
local PANIC_REASON_MAX_BYTES   = 2048
local PANIC_COMPACT_MAX_SCAN_BYTES = 4 * 1024 * 1024
local PANIC_UI_MAX_TRACE_BYTES = PANIC_TRACE_MAX_BYTES

local _type, _pcall, _xpcall, _error = type, pcall, xpcall, error
local _pairs, _ipairs, _tostring     = pairs, ipairs, tostring
local _load                          = (_type(luaBase) == "table" and luaBase.load) or load
local _floor, _min, _huge            = math.floor, math.min, math.huge
local sFind, sSub, sGmatch, sGsub    = string.find, string.sub, string.gmatch, string.gsub
local sFormat, sLower, sRep          = string.format, string.lower, string.rep
local sByte, sChar                   = string.byte, string.char
local tConcat, cYield                = table.concat, coroutine.yield

local function safeErrorText(value, maxBytes)
    local valueType = _type(value)
    local text
    if valueType == "string" then
        text = value
    elseif valueType == "number" or valueType == "boolean" or valueType == "nil" then
        local ok, result = _pcall(_tostring, value)
        text = (ok and _type(result) == "string") and result or ("<" .. valueType .. ">")
    else
        text = "<" .. valueType .. " error object>"
    end

    if _type(maxBytes) == "number" and maxBytes >= 0 and maxBytes == maxBytes
        and maxBytes ~= _huge and #text > maxBytes then
        local suffix = "[truncated]"
        if maxBytes <= #suffix then
            text = sSub(suffix, 1, maxBytes)
        else
            text = sSub(text, 1, maxBytes - #suffix) .. suffix
        end
    end
    return text
end

local function isFiniteInteger(value, minimum, maximum)
    return _type(value) == "number"
        and value == value
        and value ~= _huge
        and value ~= -_huge
        and value % 1 == 0
        and value >= minimum
        and value <= maximum
end

local function sanitizePanicText(value, maxBytes)
    local text = safeErrorText(value, maxBytes)
    local out = {}
    for i = 1, #text do
        local byte = sByte(text, i)
        if byte == 10 then
            out[#out + 1] = "\n"
        elseif byte == 9 then
            out[#out + 1] = "  "
        elseif byte >= 32 and byte <= 126 then
            out[#out + 1] = sChar(byte)
        else
            out[#out + 1] = "?"
        end
    end
    return tConcat(out)
end

local T, FS, OS = {}, {}, {}
if _type(host) == "table" then
    if _type(host.term) == "table" then
        local src = host.term
        T.getSize   = src.getSize
        T.isColor   = src.isColor or src.isColour
        T.setPos    = src.setCursorPos
        T.setBlink  = src.setCursorBlink
        T.setBg     = src.setBackgroundColor or src.setBackgroundColour
        T.setFg     = src.setTextColor or src.setTextColour
        T.clear     = src.clear
        T.clearLine = src.clearLine
        T.scroll    = src.scroll
        T.write     = src.write
        T.setPal    = src.setPaletteColor or src.setPaletteColour
        T.natPal    = src.nativePaletteColor or src.nativePaletteColour
        T.setGfx    = src.setGraphicsMode
        T.setFrozen = src.setFrozen
    end
    if _type(host.fs) == "table" then
        local src = host.fs
        FS.exists  = src.exists
        FS.isDir   = src.isDir
        FS.getSize = src.getSize
        FS.delete  = src.delete
        FS.move    = src.move
        FS.makeDir = src.makeDir
        FS.open    = src.open
    end
    if _type(host.os) == "table" then
        local src = host.os
        OS.epoch    = src.epoch
        OS.getID    = src.getComputerID
        OS.reboot   = src.reboot
        OS.shutdown = src.shutdown
    end
end

local hostInfoText     = (_type(host) == "table" and host.hostInfo ~= nil)
    and safeErrorText(host.hostInfo, 512) or "ComputerCraft"
local hostTraceback    = (_type(host) == "table" and _type(host.traceback) == "function") and host.traceback or nil
local hostDebugSetHook = (_type(host) == "table" and _type(host.debugSetHook) == "function") and host.debugSetHook or nil
local hKeys            = (_type(host) == "table" and _type(host.keys) == "table") and host.keys or {}
local keyCodeR         = (_type(hKeys.r) == "number") and hKeys.r or 82
local keyCodeS         = (_type(hKeys.s) == "number") and hKeys.s or 83

local function disarmDebugHook()
    if _type(hostDebugSetHook) == "function" then _pcall(hostDebugSetHook) end
end

local function parkAfterHostAction(actionName)
    while true do
        local yieldOk, yieldErr = _pcall(cYield)
        if not yieldOk then
            _error(actionName .. " returned and the Stage-1 coroutine cannot yield: "
                .. safeErrorText(yieldErr, 512), 0)
        end
    end
end

local function safeReboot()
    disarmDebugHook()
    if _type(OS.reboot) ~= "function" then
        _error("Stage-1 cannot reboot: host.os.reboot is unavailable", 0)
    end
    OS.reboot()
    return parkAfterHostAction("Host reboot")
end

local function safeShutdown()
    disarmDebugHook()
    if _type(OS.shutdown) ~= "function" then
        _error("Stage-1 cannot shut down: host.os.shutdown is unavailable", 0)
    end
    OS.shutdown()
    return parkAfterHostAction("Host shutdown")
end

local function safeCall(fn, ...)
    if _type(fn) == "function" then return _pcall(fn, ...) end
    return false
end

local function getTermSize()
    local ok, tw, th = safeCall(T.getSize)
    if ok and _type(tw) == "number" and _type(th) == "number"
        and tw >= 1 and th >= 1 and tw == tw and th == th
        and tw ~= _huge and th ~= _huge then
        return _floor(tw), _floor(th)
    end
    return 51, 19
end

local function getTermIsColor()
    local ok, res = safeCall(T.isColor)
    return ok and res == true
end

local w, h = getTermSize()
local isColor = getTermIsColor()
local line = 1

local COL_WHITE = 1
local COL_GRAY  = isColor and 256 or 1
local COL_CYAN  = isColor and 512 or 1
local COL_GREEN = isColor and 8192 or 1
local COL_RED   = isColor and 16384 or 1
local COL_BLACK = 32768

local function deepCopyTable(value)
    if _type(value) ~= "table" then return value end

    local copies = { [value] = {} }
    local queue = { value }
    local head = 1

    local function copyValue(item)
        if _type(item) ~= "table" then return item end
        if copies[item] == nil then
            copies[item] = {}
            queue[#queue + 1] = item
        end
        return copies[item]
    end

    while head <= #queue do
        local original = queue[head]
        head = head + 1
        local target = copies[original]
        for key, item in _pairs(original) do
            target[copyValue(key)] = copyValue(item)
        end
    end

    return copies[value]
end

local function hasFileMarker(source, expected)
    if _type(source) ~= "string" or _type(expected) ~= "string" or expected == "" then
        return false
    end
    local nl1 = sFind(source, "\n", 1, true)
    local first = nl1 and sSub(source, 1, nl1 - 1) or source
    if sSub(first, -1) == "\r" then first = sSub(first, 1, -2) end
    if first == expected then return true end
    if not nl1 then return false end
    local nl2 = sFind(source, "\n", nl1 + 1, true)
    local second = nl2 and sSub(source, nl1 + 1, nl2 - 1) or sSub(source, nl1 + 1)
    if sSub(second, -1) == "\r" then second = sSub(second, 1, -2) end
    return second == expected
end

local function readBoundedSource(handle, path, maxBytes)
    if _type(handle) ~= "table" then
        return nil, "Cannot read " .. safeErrorText(path, 256) .. ": invalid file handle"
    end
    if not isFiniteInteger(maxBytes, 1, MAX_KERNEL_SOURCE_BYTES) then
        safeCall(handle.close)
        return nil, "Cannot read " .. safeErrorText(path, 256) .. ": invalid byte limit"
    end

    local chunks = {}
    local totalBytes = 0
    local readOK, readErr = _pcall(function()
        if _type(handle.read) ~= "function" then
            _error("filesystem handle does not support bounded read()", 0)
        end
        while true do
            local remaining = maxBytes - totalBytes
            local readSize = _min(SOURCE_READ_CHUNK_BYTES, remaining + 1)
            local chunk, detail = handle.read(readSize)
            if chunk == nil then
                if detail ~= nil then _error(safeErrorText(detail, 512), 0) end
                break
            end
            if _type(chunk) ~= "string" then
                _error("read() returned " .. _type(chunk) .. " instead of text", 0)
            end
            if chunk == "" then break end
            if #chunk > readSize then _error("read() exceeded requested size", 0) end
            if #chunk > remaining then
                _error("source exceeds configured limit of " .. safeErrorText(maxBytes, 32) .. " bytes", 0)
            end
            totalBytes = totalBytes + #chunk
            chunks[#chunks + 1] = chunk
        end
    end)

    local closeOK, closeResult, closeErr = _pcall(function()
        if _type(handle.close) ~= "function" then
            _error("filesystem handle does not support close()", 0)
        end
        return handle.close()
    end)
    local closeFailure = nil
    if not closeOK then
        closeFailure = closeResult
    elseif closeResult == false then
        closeFailure = closeErr or "close returned false"
    end
    if not readOK then
        local detail = "read failed: " .. safeErrorText(readErr, 1024)
        if closeFailure ~= nil then detail = detail .. "; close failed: " .. safeErrorText(closeFailure, 512) end
        return nil, "Cannot read " .. safeErrorText(path, 256) .. ": " .. detail
    end
    if closeFailure ~= nil then
        return nil, "Cannot close " .. safeErrorText(path, 256) .. ": " .. safeErrorText(closeFailure, 512)
    end
    local concatOK, source = _pcall(tConcat, chunks)
    if not concatOK then
        return nil, "source concatenation failed: " .. safeErrorText(source, 512)
    end
    return source
end

local function bootPrint(tag, msg, tagCol)
    local curW, curH = getTermSize()
    w, h = curW, curH

    local tagStr = sGsub(sGsub(safeErrorText(tag, 128), "\r", ""), "\n", " ")
    local prefix = "[" .. tagStr .. "] "
    local rawMsg = sGsub(sGsub(safeErrorText(msg, 8192), "\r", ""), "\t", "  ")

    local function prepareRow()
        if line > curH then
            safeCall(T.scroll, 1)
            line = curH
        end
        safeCall(T.setPos, 1, line)
        safeCall(T.setBg, COL_BLACK)
        safeCall(T.clearLine)
    end

    local indentW = (#prefix < curW - 8) and #prefix or (curW > 4 and 2 or 0)
    local indent = (indentW > 0) and sRep(" ", indentW) or ""
    local firstRow = true

    for segment in sGmatch(rawMsg .. "\n", "(.-)\n") do
        local pos, segLen = 1, #segment
        repeat
            prepareRow()
            if firstRow then
                firstRow = false
                if #prefix >= curW then
                    safeCall(T.setFg, tagCol or COL_CYAN)
                    safeCall(T.write, sSub(prefix, 1, curW))
                else
                    safeCall(T.setFg, tagCol or COL_CYAN)
                    safeCall(T.write, prefix)
                    safeCall(T.setFg, COL_WHITE)
                    local avail = curW - #prefix
                    if segLen > 0 and avail > 0 then
                        safeCall(T.write, sSub(segment, pos, pos + avail - 1))
                        pos = pos + avail
                    end
                end
            else
                safeCall(T.setFg, COL_WHITE)
                if indentW > 0 then safeCall(T.write, indent) end
                local avail = curW - indentW
                if avail < 1 then avail = curW end
                if segLen > 0 then
                    safeCall(T.write, sSub(segment, pos, pos + avail - 1))
                    pos = pos + avail
                end
            end
            line = line + 1
        until pos > segLen
    end
end

local function writePanicDump(reason, trace)
    local ok, saved = _pcall(function()
        if _type(FS.exists) ~= "function" or _type(FS.isDir) ~= "function"
            or _type(FS.open) ~= "function" or _type(FS.delete) ~= "function"
            or _type(FS.move) ~= "function" or _type(FS.makeDir) ~= "function" then
            _error("Required filesystem primitives are unavailable", 0)
        end

        local function pathExists(path)
            local okCall, res = _pcall(FS.exists, path)
            if not okCall then _error("Cannot inspect " .. path .. ": " .. safeErrorText(res, 512), 0) end
            return res == true
        end

        local function pathIsDirectory(path)
            local okCall, res = _pcall(FS.isDir, path)
            if not okCall then _error("Cannot inspect directory " .. path .. ": " .. safeErrorText(res, 512), 0) end
            return res == true
        end

        local function fileSize(path)
            if not pathExists(path) then return 0 end
            if pathIsDirectory(path) then _error("Panic log path is a directory: " .. path, 0) end
            if _type(FS.getSize) ~= "function" then
                _error("Filesystem lacks getSize(); refusing an unbounded panic write", 0)
            end
            local sizeOk, size = _pcall(FS.getSize, path)
            if not sizeOk or not isFiniteInteger(size, 0, _huge - 1) then
                _error("Cannot verify panic log size for " .. path .. ": " .. safeErrorText(size, 512), 0)
            end
            return size
        end

        local function deleteFile(path)
            if not pathExists(path) then return true end
            if pathIsDirectory(path) then _error("Refusing to delete panic log directory: " .. path, 0) end
            local delOk, delErr = _pcall(FS.delete, path)
            if not delOk then _error("Cannot delete " .. path .. ": " .. safeErrorText(delErr, 512), 0) end
            if pathExists(path) then _error("Filesystem did not remove " .. path, 0) end
            return true
        end

        local function moveFile(source, destination)
            if not pathExists(source) then _error("Missing panic log source: " .. source, 0) end
            if pathIsDirectory(source) then _error("Refusing to move panic log directory: " .. source, 0) end
            if pathExists(destination) then _error("Panic log destination already exists: " .. destination, 0) end
            if pathIsDirectory(destination) then _error("Refusing to replace panic log directory: " .. destination, 0) end
            local moveOk, moveErr = _pcall(FS.move, source, destination)
            if not moveOk then _error("Cannot move " .. source .. ": " .. safeErrorText(moveErr, 512), 0) end
            if pathExists(source) or not pathExists(destination) then
                _error("Filesystem did not complete move " .. source .. " -> " .. destination, 0)
            end
            return true
        end

        local function closeChecked(handle, label)
            if _type(handle) ~= "table" or _type(handle.close) ~= "function" then
                _error("Cannot close " .. label .. ": handle lacks close()", 0)
            end
            local closeOk, closeRes, closeErr = _pcall(handle.close)
            if not closeOk then _error("Cannot close " .. label .. ": " .. safeErrorText(closeRes, 512), 0) end
            if closeRes == false then
                _error("Cannot close " .. label .. ": " .. safeErrorText(closeErr or "close rejected", 512), 0)
            end
        end

        local function recoverTemporary(path, temporary)
            if not pathExists(temporary) then return end
            if pathExists(path) or fileSize(temporary) ~= PANIC_LOG_MAX_BYTES then
                deleteFile(temporary)
                return
            end
            moveFile(temporary, path)
        end

        local function recoverRotation(rotationTemporary)
            if not pathExists(rotationTemporary) then return end
            if pathExists(PANIC_LOG_BACKUP) then
                deleteFile(rotationTemporary)
            else
                moveFile(rotationTemporary, PANIC_LOG_BACKUP)
            end
        end

        local function compactLog(path, temporary)
            local size = fileSize(path)
            if size <= PANIC_LOG_MAX_BYTES then return true end

            deleteFile(temporary)
            local openOk, source, openErr = _pcall(FS.open, path, "rb")
            if not openOk or not source then
                _error("Cannot open oversized panic log: "
                    .. safeErrorText(openOk and openErr or source, 512), 0)
            end
            if _type(source) ~= "table" or _type(source.read) ~= "function" then
                local closeOk, closeErr = _pcall(closeChecked, source, "oversized panic log without read()")
                if not closeOk then
                    _error("Filesystem handle lacks bounded read() support; close failed: "
                        .. safeErrorText(closeErr, 512), 0)
                end
                _error("Filesystem handle lacks bounded read() support", 0)
            end

            local useSeek = false
            if _type(source.seek) == "function" then
                local seekOk, startPos, seekErr = _pcall(source.seek, "end", -PANIC_LOG_MAX_BYTES)
                if seekOk and startPos == size - PANIC_LOG_MAX_BYTES then
                    useSeek = true
                else
                    local closeOk, closeErr = _pcall(closeChecked, source, "oversized panic log after failed seek")
                    if not closeOk then
                        _error("Cannot close panic log after failed seek: " .. safeErrorText(closeErr, 512), 0)
                    end
                    openOk, source, openErr = _pcall(FS.open, path, "rb")
                    if not openOk or not source then
                        _error("Cannot reopen oversized panic log: "
                            .. safeErrorText(openOk and openErr or source, 512), 0)
                    end
                    if _type(source) ~= "table" or _type(source.read) ~= "function" then
                        local closeOk, closeErr = _pcall(closeChecked, source, "reopened panic log without read()")
                        if not closeOk then
                            _error("Filesystem handle lacks bounded read() support; close failed: "
                                .. safeErrorText(closeErr, 512), 0)
                        end
                        _error("Filesystem handle lacks bounded read() support", 0)
                    end
                end
            end

            local tailQueue, qHead, qTail
            if not useSeek then
                if size > PANIC_COMPACT_MAX_SCAN_BYTES then
                    local closeOk, closeErr = _pcall(closeChecked, source, "oversized panic log")
                    if not closeOk then
                        _error("Cannot close oversized panic log: " .. safeErrorText(closeErr, 512), 0)
                    end
                    _error("Cannot compact panic log without seek(): file exceeds bounded scan limit of "
                        .. PANIC_COMPACT_MAX_SCAN_BYTES .. " bytes; original log preserved", 0)
                end

                tailQueue, qHead, qTail = {}, 1, 0
                local buffered = 0
                local scanOk, scanErr = _pcall(function()
                    local scanned = 0
                    while true do
                        local readSize = _min(COMPACT_CHUNK_BYTES, size - scanned)
                        if readSize <= 0 then break end
                        local rOk, chunk, detail = _pcall(source.read, readSize)
                        if not rOk then _error(safeErrorText(chunk, 512), 0) end
                        if chunk == nil then
                            if detail ~= nil then _error(safeErrorText(detail, 512), 0) end
                            break
                        end
                        if _type(chunk) ~= "string" then _error("Invalid panic log read result", 0) end
                        if chunk == "" then break end
                        if #chunk > readSize then _error("Panic log read exceeded requested size", 0) end
                        scanned = scanned + #chunk
                        qTail = qTail + 1
                        tailQueue[qTail] = chunk
                        buffered = buffered + #chunk
                        while qHead <= qTail and (buffered - #tailQueue[qHead]) >= PANIC_LOG_MAX_BYTES do
                            buffered = buffered - #tailQueue[qHead]
                            tailQueue[qHead] = nil
                            qHead = qHead + 1
                        end
                    end
                    if scanned ~= size then
                        _error("Could not scan the complete panic log within its verified size", 0)
                    end
                end)
                if not scanOk then
                    local closeOk, closeErr = _pcall(closeChecked, source, "panic log after failed scan")
                    if not closeOk then
                        _error("Panic log scan failed: " .. safeErrorText(scanErr, 512)
                            .. "; close failed: " .. safeErrorText(closeErr, 512), 0)
                    end
                    _error("Cannot scan oversized panic log: " .. safeErrorText(scanErr, 1024), 0)
                end
                if buffered < PANIC_LOG_MAX_BYTES then
                    local closeOk, closeErr = _pcall(closeChecked, source, "panic log after incomplete scan")
                    if not closeOk then _error(safeErrorText(closeErr, 512), 0) end
                    _error("Could not read the complete bounded panic log tail", 0)
                end
                local excess = buffered - PANIC_LOG_MAX_BYTES
                if excess > 0 then
                    tailQueue[qHead] = sSub(tailQueue[qHead], excess + 1)
                end
            end

            local dstOpenOk, dst, dstErr = _pcall(FS.open, temporary, "wb")
            if not dstOpenOk or _type(dst) ~= "table" then
                local closeOk, closeErr = _pcall(closeChecked, source, "panic log source")
                if not closeOk then
                    _error("Cannot create compact panic log: " .. safeErrorText(dstOpenOk and dstErr or dst, 512)
                        .. "; source close failed: " .. safeErrorText(closeErr, 512), 0)
                end
                _error("Cannot create compact panic log: " .. safeErrorText(dstOpenOk and dstErr or dst, 512), 0)
            end
            if _type(dst.write) ~= "function" then
                local srcCloseOk, srcCloseErr = _pcall(closeChecked, source, "panic log source without destination write()")
                local dstCloseOk, dstCloseErr = _pcall(closeChecked, dst, "compact panic log without write()")
                local cleanupOk, cleanupErr = _pcall(deleteFile, temporary)
                if not srcCloseOk or not dstCloseOk or not cleanupOk then
                    _error("Filesystem handle lacks write(); cleanup failures: source="
                        .. safeErrorText(srcCloseErr, 256) .. ", destination="
                        .. safeErrorText(dstCloseErr, 256) .. ", temporary="
                        .. safeErrorText(cleanupErr, 256), 0)
                end
                _error("Filesystem handle lacks write()", 0)
            end

            local copied = 0
            local copyOk, copyErr = _pcall(function()
                if not useSeek then
                    for i = qHead, qTail do
                        local chunk = tailQueue[i]
                        if #chunk > 0 then
                            local wOk, wRes, wErr = _pcall(dst.write, chunk)
                            if not wOk then _error(safeErrorText(wRes, 512), 0) end
                            if wRes == false then _error(safeErrorText(wErr or "panic log write rejected", 512), 0) end
                            copied = copied + #chunk
                        end
                    end
                else
                    while copied < PANIC_LOG_MAX_BYTES do
                        local remaining = PANIC_LOG_MAX_BYTES - copied
                        local readSize = _min(COMPACT_CHUNK_BYTES, remaining)
                        local rOk, chunk, detail = _pcall(source.read, readSize)
                        if not rOk then _error(safeErrorText(chunk, 512), 0) end
                        if chunk == nil then
                            if detail ~= nil then _error(safeErrorText(detail, 512), 0) end
                            break
                        end
                        if _type(chunk) ~= "string" then _error("Invalid panic log read result", 0) end
                        if chunk == "" then break end
                        if #chunk > readSize then _error("Panic log read exceeded requested size", 0) end
                        local wOk, wRes, wErr = _pcall(dst.write, chunk)
                        if not wOk then _error(safeErrorText(wRes, 512), 0) end
                        if wRes == false then _error(safeErrorText(wErr or "panic log write rejected", 512), 0) end
                        copied = copied + #chunk
                    end
                end
            end)

            local srcCloseOk, srcCloseErr = _pcall(closeChecked, source, "panic log source")
            local dstCloseOk, dstCloseErr = _pcall(closeChecked, dst, "compact panic log")

            if not copyOk then
                _pcall(deleteFile, temporary)
                _error("Cannot compact panic log: " .. safeErrorText(copyErr, 1024), 0)
            end
            if not srcCloseOk then
                _pcall(deleteFile, temporary)
                _error(safeErrorText(srcCloseErr, 512), 0)
            end
            if not dstCloseOk then
                _pcall(deleteFile, temporary)
                _error(safeErrorText(dstCloseErr, 512), 0)
            end
            if copied ~= PANIC_LOG_MAX_BYTES or fileSize(temporary) ~= PANIC_LOG_MAX_BYTES then
                _pcall(deleteFile, temporary)
                _error("Compact panic log size verification failed", 0)
            end

            deleteFile(path)
            moveFile(temporary, path)
            if fileSize(path) > PANIC_LOG_MAX_BYTES then
                _error("Compacted panic log exceeds its byte limit", 0)
            end
            return true
        end

        local activeTemp = PANIC_LOG .. ".compact"
        local backupTemp = PANIC_LOG_BACKUP .. ".compact"
        local rotationTemp = PANIC_LOG_BACKUP .. ".rotate"

        if not pathExists("/var/log") then
            local mkOk, mkErr = _pcall(FS.makeDir, "/var/log")
            if not mkOk then _error("Cannot create /var/log: " .. safeErrorText(mkErr, 512), 0) end
        end
        if not pathIsDirectory("/var/log") then _error("/var/log is not a directory", 0) end

        recoverRotation(rotationTemp)
        recoverTemporary(PANIC_LOG, activeTemp)
        recoverTemporary(PANIC_LOG_BACKUP, backupTemp)
        compactLog(PANIC_LOG, activeTemp)
        compactLog(PANIC_LOG_BACKUP, backupTemp)

        local reasonText = safeErrorText(reason, PANIC_REASON_MAX_BYTES)
        local traceText = (trace ~= nil) and safeErrorText(trace, PANIC_TRACE_MAX_BYTES) or nil
        local hostText = safeErrorText(hostInfoText, 512)

        local utcOk, utcVal = safeCall(OS.epoch, "utc")
        local utcText = (utcOk and utcVal ~= nil) and safeErrorText(utcVal, 64) or "unknown"

        local lines = {
            "========================================",
            "PANIC UTC: " .. utcText,
            "HOST     : " .. hostText,
            "REASON   : " .. reasonText,
        }
        if traceText then lines[#lines + 1] = "TRACE    : " .. traceText end
        local entry = tConcat(lines, "\n") .. "\n"
        if #entry > PANIC_LOG_MAX_BYTES then
            _error("Panic entry exceeds the configured byte limit", 0)
        end

        if fileSize(PANIC_LOG) + #entry > PANIC_LOG_MAX_BYTES then
            if pathExists(rotationTemp) then deleteFile(rotationTemp) end
            if pathExists(PANIC_LOG_BACKUP) then
                moveFile(PANIC_LOG_BACKUP, rotationTemp)
            end

            local rotateOk, rotateErr = _pcall(moveFile, PANIC_LOG, PANIC_LOG_BACKUP)
            if not rotateOk then
                if pathExists(rotationTemp) and not pathExists(PANIC_LOG_BACKUP) then
                    local restoreOk, restoreErr = _pcall(moveFile, rotationTemp, PANIC_LOG_BACKUP)
                    if not restoreOk then
                        _error("Panic log rotation failed: " .. safeErrorText(rotateErr, 512)
                            .. "; previous backup restore failed: " .. safeErrorText(restoreErr, 512), 0)
                    end
                end
                _error("Panic log rotation failed: " .. safeErrorText(rotateErr, 1024), 0)
            end

            if pathExists(rotationTemp) then deleteFile(rotationTemp) end
            if fileSize(PANIC_LOG_BACKUP) > PANIC_LOG_MAX_BYTES then
                _error("Rotated panic backup exceeds its byte limit", 0)
            end
        end

        local openOk, file, openErr = _pcall(FS.open, PANIC_LOG, "ab")
        if not openOk or _type(file) ~= "table" then
            _error("Cannot open panic log: " .. safeErrorText(openOk and openErr or file, 512), 0)
        end
        if _type(file.write) ~= "function" then
            local closeOk, closeErr = _pcall(closeChecked, file, "panic log handle without write()")
            if not closeOk then
                _error("Panic log handle lacks write(); close failed: " .. safeErrorText(closeErr, 512), 0)
            end
            _error("Panic log handle lacks write()", 0)
        end

        local wOk, wRes, wErr = _pcall(file.write, entry)
        local cOk, cErr = _pcall(closeChecked, file, "panic log")
        if not wOk then _error("Cannot write panic log: " .. safeErrorText(wRes, 512), 0) end
        if wRes == false then _error("Cannot write panic log: " .. safeErrorText(wErr or "write rejected", 512), 0) end
        if not cOk then _error(safeErrorText(cErr, 512), 0) end

        local finalSize = fileSize(PANIC_LOG)
        if finalSize > PANIC_LOG_MAX_BYTES then
            compactLog(PANIC_LOG, activeTemp)
            finalSize = fileSize(PANIC_LOG)
        end
        if finalSize > PANIC_LOG_MAX_BYTES then _error("Panic log byte limit was exceeded", 0) end
        if fileSize(PANIC_LOG_BACKUP) > PANIC_LOG_MAX_BYTES then
            _error("Panic backup byte limit was exceeded", 0)
        end
        return true
    end)
    return ok and saved == true
end

local function kernelPanic(reason, trace)
    disarmDebugHook()

    local dumped = writePanicDump(reason, trace)

    safeCall(T.setGfx, 0)
    safeCall(T.setFrozen, false)
    if _type(T.setPal) == "function" and _type(T.natPal) == "function" then
        for _, col in _ipairs({ COL_BLACK, COL_WHITE, COL_GRAY, COL_RED }) do
            local okPal, r, g, b = _pcall(T.natPal, col)
            if okPal and r ~= nil then _pcall(T.setPal, col, r, g, b) end
        end
    end

    local curW, curH = getTermSize()
    local curColor = getTermIsColor()
    local cGray = curColor and 256 or 1
    local cRed  = curColor and 16384 or 1

    safeCall(T.setBlink, false)

    safeCall(T.setBg, COL_BLACK)
    safeCall(T.setFg, COL_WHITE)
    safeCall(T.clear)

    local headerText = " === NYXOS KERNEL PANIC ==="
    if #headerText < curW then
        headerText = headerText .. sRep(" ", curW - #headerText)
    else
        headerText = sSub(headerText, 1, curW)
    end
    safeCall(T.setBg, curColor and cRed or COL_WHITE)
    safeCall(T.setFg, curColor and COL_WHITE or COL_BLACK)
    safeCall(T.setPos, 1, 1)
    safeCall(T.write, headerText)

    safeCall(T.setBg, COL_BLACK)
    local bodyStart = (curH >= 5) and 3 or 2
    local bodyEnd = (curH >= 6) and (curH - 3) or (curH - 2)
    local visibleLimit = bodyEnd - bodyStart + 1
    if visibleLimit < 0 then visibleLimit = 0 end

    local bodyRows = {}
    local bodyTruncated = false
    local function addPanicRow(text, color)
        if #bodyRows >= visibleLimit then
            bodyTruncated = true
            return false
        end
        bodyRows[#bodyRows + 1] = { text = text, col = color }
        return true
    end

    local function collectWrapped(text, color)
        if visibleLimit == 0 then
            bodyTruncated = true
            return
        end
        local clean = sanitizePanicText(text, PANIC_UI_MAX_TRACE_BYTES)
        for segment in sGmatch(clean .. "\n", "(.-)\n") do
            if #segment == 0 then
                if not addPanicRow("", color) then return end
            else
                local idx, segLen = 1, #segment
                while idx <= segLen do
                    local part = sSub(segment, idx, idx + curW - 1)
                    if not addPanicRow(part, color) then return end
                    idx = idx + curW
                end
            end
        end
    end

    local reasonText = safeErrorText(reason, PANIC_REASON_MAX_BYTES)
    local traceText = (trace ~= nil) and safeErrorText(trace, PANIC_UI_MAX_TRACE_BYTES) or ""
    collectWrapped("Reason: " .. reasonText, cRed)
    if traceText ~= "" and #bodyRows < visibleLimit then
        addPanicRow("", COL_WHITE)
        if #bodyRows < visibleLimit then collectWrapped(traceText, cGray) end
    elseif traceText ~= "" then
        bodyTruncated = true
    end

    if bodyTruncated and #bodyRows > 0 then
        local last = bodyRows[#bodyRows]
        if curW >= 4 then
            last.text = sSub(last.text, 1, curW - 3) .. "..."
        else
            last.text = sSub(last.text, 1, curW)
        end
    end

    for i = 1, #bodyRows do
        local row = bodyRows[i]
        safeCall(T.setFg, row.col or COL_WHITE)
        safeCall(T.setPos, 1, bodyStart + i - 1)
        safeCall(T.write, row.text)
    end

    if curH >= 3 then
        local statusMsg = dumped and ("Dump saved: " .. PANIC_LOG) or "Dump failed (disk unavailable)"
        safeCall(T.setFg, cGray)
        safeCall(T.setPos, 1, curH - 1)
        safeCall(T.write, sSub(statusMsg, 1, curW))
    end
    if curH >= 2 then
        local footerMsg = (curW >= 26) and "[R] Reboot   [S] Shutdown" or "[R]Reboot [S]Off"
        safeCall(T.setFg, COL_WHITE)
        safeCall(T.setPos, 1, curH)
        safeCall(T.write, sSub(footerMsg, 1, curW))
    end

    while true do
        local yieldOk, ev, p1, p2 = _pcall(cYield)
        if not yieldOk then return safeShutdown() end
        if ev == "key" and not p2 then
            if p1 == keyCodeR then return safeReboot() end
            if p1 == keyCodeS then return safeShutdown() end
        elseif ev == "char" and _type(p1) == "string" then
            local c = sLower(p1)
            if c == "r" then return safeReboot() end
            if c == "s" then return safeShutdown() end
        elseif ev == "terminate" then
            return safeShutdown()
        end
    end
end

if _type(host) ~= "table" or _type(luaBase) ~= "table" then
    kernelPanic("Invalid Stage-0 handoff", "Stage-0 did not provide host and luaBase tables")
end

local buildContract = host.buildContract
if _type(buildContract) ~= "table" or _type(buildContract.manifest) ~= "table"
    or _type(buildContract.sha256) ~= "function" or _type(buildContract.manifestSource) ~= "string"
    or _type(buildContract.manifestSha256) ~= "string" or #buildContract.manifestSha256 ~= 64
    or sFind(buildContract.manifestSha256, "^[0-9a-f]+$") == nil
    or _type(buildContract.verified) ~= "table" or buildContract.verified.stage1 ~= true then
    kernelPanic("Invalid build manifest contract", "Stage-0 did not pass a verified build contract")
end

local buildManifest = buildContract.manifest
local manifestHashOK, manifestHash = _pcall(buildContract.sha256, buildContract.manifestSource)
if not manifestHashOK or manifestHash ~= buildContract.manifestSha256 then
    kernelPanic("Invalid build manifest contract", "Manifest SHA-256 verification failed")
end
if buildManifest.schema ~= 1
    or buildManifest.product ~= EXPECTED_PRODUCT
    or buildManifest.buildId ~= EXPECTED_BUILD_ID
    or buildManifest.stage1Abi ~= EXPECTED_STAGE1_ABI
    or buildManifest.kernelAbi ~= EXPECTED_KERNEL_ABI
    or buildManifest.componentAbi ~= EXPECTED_COMPONENT_ABI
    or buildManifest.stage1Version ~= EXPECTED_STAGE1_VERSION
    or buildManifest.kernelVersion ~= EXPECTED_KERNEL_VERSION
    or not isFiniteInteger(buildManifest.fileCount, 1, 128)
    or _type(buildManifest.files) ~= "table"
    or #buildManifest.files ~= buildManifest.fileCount
    or _type(buildManifest.filesById) ~= "table" then
    kernelPanic("Invalid build manifest contract", "Build identity, schema, version, or ABI mismatch")
end

safeCall(T.setBg, COL_BLACK)
safeCall(T.setFg, COL_WHITE)
safeCall(T.setBlink, false)
safeCall(T.clear)

bootPrint("BOOT", "NyxOS Stage-1 Bootloader v" .. EXPECTED_STAGE1_VERSION .. " (Verified Build)", COL_CYAN)
bootPrint("HOST", hostInfoText, COL_GRAY)

local hwKind = host.turtle and "Turtle"
    or (host.pocket and "Pocket"
    or (isColor and "Advanced Computer" or "Standard Computer"))
local idOk, idVal = safeCall(OS.getID)
local compIdText = (idOk and idVal ~= nil) and safeErrorText(idVal, 64) or "?"
bootPrint("HW  ", sFormat("%s | ID:%s | %dx%d", hwKind, compIdText, w, h), COL_GRAY)

local kernelRecord = buildManifest.filesById.kernel
if _type(kernelRecord) ~= "table"
    or kernelRecord.path ~= KERNEL_PATH
    or kernelRecord.kind ~= "kernel"
    or kernelRecord.abi ~= EXPECTED_KERNEL_ABI
    or not isFiniteInteger(kernelRecord.size, 1, MAX_KERNEL_SOURCE_BYTES)
    or not isFiniteInteger(kernelRecord.maxBytes, kernelRecord.size, MAX_KERNEL_SOURCE_BYTES)
    or _type(kernelRecord.sha256) ~= "string"
    or #kernelRecord.sha256 ~= 64
    or sFind(kernelRecord.sha256, "^[0-9a-f]+$") == nil then
    kernelPanic("Invalid kernel manifest record", "Manifest kernel metadata failed validation")
end

local kernelMaxBytes = kernelRecord.maxBytes

if _type(FS.exists) ~= "function" or _type(FS.isDir) ~= "function" or _type(FS.open) ~= "function" then
    kernelPanic("Filesystem unavailable", "Stage-0 did not provide required fs primitives")
end

local existsOk, kernelExists = _pcall(FS.exists, KERNEL_PATH)
if not existsOk then
    kernelPanic("Cannot inspect kernel path: " .. KERNEL_PATH, safeErrorText(kernelExists, 1024))
end
if kernelExists ~= true then
    kernelPanic("Kernel binary not found: " .. KERNEL_PATH)
end

local dirOk, kernelIsDir = _pcall(FS.isDir, KERNEL_PATH)
if not dirOk then
    kernelPanic("Cannot stat kernel path: " .. KERNEL_PATH, safeErrorText(kernelIsDir, 1024))
end
if kernelIsDir == true then
    kernelPanic("Kernel path is a directory: " .. KERNEL_PATH)
end

local openOk, kf, openErr = _pcall(FS.open, KERNEL_PATH, "rb")
if not openOk then
    kernelPanic("Cannot open kernel: " .. KERNEL_PATH, safeErrorText(kf, 1024))
end
if not kf then
    kernelPanic("Cannot open kernel: " .. KERNEL_PATH, safeErrorText(openErr, 1024))
end

local kSrc, readErr = readBoundedSource(kf, KERNEL_PATH, kernelMaxBytes)
if kSrc == nil then
    kernelPanic("Cannot load kernel source: " .. KERNEL_PATH, readErr)
end

if #kSrc ~= kernelRecord.size then
    kernelPanic("Kernel deployment integrity check failed",
        sFormat("Kernel size mismatch (%d bytes vs expected %d)", #kSrc, kernelRecord.size))
end

local kernelDigestOK, kernelDigest = _pcall(buildContract.sha256, kSrc)
if not kernelDigestOK then
    kernelPanic("Kernel deployment integrity check failed",
        "Cannot compute kernel SHA-256: " .. safeErrorText(kernelDigest, 1024))
end
if kernelDigest ~= kernelRecord.sha256 then
    kernelPanic("Kernel deployment integrity check failed",
        "Kernel SHA-256 does not match the verified build manifest")
end

local expectedKernelMarker = sFormat(
    "-- NYXOS-FILE id=kernel kind=kernel abi=%d build=%s",
    kernelRecord.abi, buildManifest.buildId)
if not hasFileMarker(kSrc, expectedKernelMarker) then
    kernelPanic("Kernel deployment integrity check failed",
        "Kernel NYXOS-FILE header marker mismatch")
end

buildContract.verified.kernel = true

bootPrint("BUILD", buildManifest.buildId .. " | ABI " .. safeErrorText(buildManifest.kernelAbi, 16), COL_GRAY)
bootPrint("LOAD", "Compiling " .. KERNEL_PATH .. " (" .. safeErrorText(#kSrc, 16) .. " bytes)...", COL_CYAN)

local kernelLuaBase = deepCopyTable(luaBase)
local kEnv = {}
for k, v in _pairs(kernelLuaBase) do kEnv[k] = v end
kEnv._G = kEnv
kEnv._HOST = hostInfoText

if _type(_load) ~= "function" then
    kernelPanic("Lua loader unavailable", "luaBase.load is not a function")
end

local function kernelLoad(source, chunkName, mode, env)
    if env == nil then env = kEnv end
    return _load(source, chunkName, mode, env)
end
kernelLuaBase.load = kernelLoad
kEnv.load = kernelLoad

local kernelMain, loadErr = _load(kSrc, "@" .. KERNEL_PATH, "t", kEnv)
if not kernelMain then
    kernelPanic("Kernel syntax error", safeErrorText(loadErr, 4096))
end

bootPrint("OK  ", "Transferring control to Microkernel...", COL_GREEN)

local ok, panicErr = _xpcall(function()
    return kernelMain(host, kernelLuaBase, bootPrint)
end, function(e)
    disarmDebugHook()
    local msg = safeErrorText(e, PANIC_TRACE_MAX_BYTES)
    if _type(hostTraceback) == "function" then
        local tbOk, tb = _pcall(hostTraceback, msg, 2)
        if tbOk and _type(tb) == "string" then
            return safeErrorText(tb, PANIC_TRACE_MAX_BYTES)
        end
    end
    return msg
end)

if not ok then
    kernelPanic("Unhandled kernel exception", panicErr)
end

safeShutdown()
