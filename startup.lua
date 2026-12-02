-- /startup.lua | NyxOS Stage-0 Boot Sector (TLCO / UnBIOS)
-- NYXOS-FILE id=stage0 kind=stage0 abi=1 build=nyxos-0.5.23

if type(_HOST) == "string" and _HOST:find("NyxOS%-UnBIOS") then return end

local STAGE1_PATH              = "/boot/boot.lua"
local KERNEL_PATH              = "/boot/kernel.lua"
local MAX_STAGE1_SOURCE_BYTES  = 64 * 1024
local SOURCE_READ_CHUNK_BYTES  = 4096

local BUILD_MANIFEST_PATH      = "/boot/build.manifest"
local MAX_BUILD_MANIFEST_BYTES = 16 * 1024
local EXPECTED_PRODUCT         = "NyxOS"
local EXPECTED_BUILD_ID        = "nyxos-0.5.23"
local EXPECTED_KERNEL_VERSION  = "NyxOS 0.5.23"
local EXPECTED_STAGE1_VERSION  = "0.2.5"
local EXPECTED_STAGE1_ABI      = 2
local EXPECTED_KERNEL_ABI      = 3
local EXPECTED_COMPONENT_ABI   = 2
local EXPECTED_MANIFEST_SHA256 = "5dfdd2cb916072603b177790d95f1e2d1f242f856b36cf0b139142962d8a656d"

local RECOVERY_TIMEOUT_SECONDS = 0.8
local PANIC_TIMEOUT_SECONDS    = 15
local MAX_PANIC_ERROR_BYTES     = 8192

local nativeError        = _G.error
local nativePcall        = _G.pcall
local nativeXpcall       = _G.xpcall
local nativeType         = _G.type
local nativePairs        = _G.pairs
local nativeIpairs       = _G.ipairs
local nativeSelect       = _G.select
local nativeTostring     = _G.tostring
local nativeTonumber     = _G.tonumber
local nativeLoad         = _G.load
local nativeMathFloor    = math.floor
local nativeMathMin      = math.min
local nativeMathHuge     = math.huge
local nativeStrByte      = string.byte
local nativeStrChar      = string.char
local nativeStrRep       = string.rep
local nativeStrFormat    = string.format
local nativeStrSub       = string.sub
local nativeStrFind      = string.find
local nativeStrMatch     = string.match
local nativeStrGsub      = string.gsub
local nativeStrGmatch    = string.gmatch
local nativeTableConcat  = table.concat
local nativeCoroYield    = coroutine.yield

local PAL = {
    white     = (nativeType(_G.colors) == "table" and _G.colors.white)     or 1,
    yellow    = (nativeType(_G.colors) == "table" and _G.colors.yellow)    or 16,
    lightGray = (nativeType(_G.colors) == "table" and _G.colors.lightGray) or 256,
    red       = (nativeType(_G.colors) == "table" and _G.colors.red)       or 16384,
    black     = (nativeType(_G.colors) == "table" and _G.colors.black)     or 32768,
}

local function readBoundedSource(path, maxBytes)
    if nativeType(path) ~= "string" or path == "" then
        return nil, "invalid source path"
    end
    if nativeType(maxBytes) ~= "number" or maxBytes ~= maxBytes
        or maxBytes == nativeMathHuge or maxBytes < 1 or maxBytes % 1 ~= 0 then
        return nil, "invalid byte limit"
    end
    if nativeType(fs) ~= "table" or nativeType(fs.open) ~= "function" then
        return nil, "filesystem API unavailable"
    end
    if nativeType(fs.isDir) == "function" then
        local dirOK, isDir = nativePcall(fs.isDir, path)
        if not dirOK then return nil, "stat failed: " .. nativeTostring(isDir) end
        if isDir then return nil, "path is a directory" end
    end

    local openOK, handle, openErr = nativePcall(fs.open, path, "rb")
    if not openOK then return nil, "open failed: " .. nativeTostring(handle) end
    if not handle then return nil, "open failed: " .. nativeTostring(openErr or "no handle returned") end

    local chunks = {}
    local totalBytes = 0
    local readOK, readErr = nativePcall(function()
        if nativeType(handle.read) ~= "function" then
            nativeError("filesystem handle does not support bounded read()", 0)
        end
        while true do
            local remaining = maxBytes - totalBytes
            local readSize = nativeMathMin(SOURCE_READ_CHUNK_BYTES, remaining + 1)
            local chunk, detail = handle.read(readSize)
            if chunk == nil then
                if detail ~= nil then nativeError(detail, 0) end
                break
            end
            if nativeType(chunk) ~= "string" then
                nativeError("read() returned " .. nativeType(chunk) .. " instead of text", 0)
            end
            if chunk == "" then break end
            if #chunk > readSize then
                nativeError("read() returned more bytes than requested", 0)
            end
            if #chunk > remaining then
                nativeError("source exceeds configured limit of " .. nativeTostring(maxBytes) .. " bytes", 0)
            end
            totalBytes = totalBytes + #chunk
            chunks[#chunks + 1] = chunk
        end
    end)

    local closeOK, closeResult, closeErr = nativePcall(function()
        if nativeType(handle.close) ~= "function" then
            nativeError("filesystem handle does not support close()", 0)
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
        local detail = "read failed: " .. nativeTostring(readErr)
        if closeFailure ~= nil then detail = detail .. "; close failed: " .. nativeTostring(closeFailure) end
        return nil, detail
    end
    if closeFailure ~= nil then
        return nil, "close failed: " .. nativeTostring(closeFailure)
    end
    local concatOK, source = nativePcall(nativeTableConcat, chunks)
    if not concatOK then
        return nil, "source concatenation failed: " .. nativeTostring(source)
    end
    return source
end

local function safeErrorText(value)
    local valueType = nativeType(value)
    if valueType == "string" then return value end
    if valueType == "number" or valueType == "boolean" or valueType == "nil" then
        return nativeTostring(value)
    end
    return "(" .. valueType .. " error object)"
end

local SHA256_K = {
    0x428a2f98,0x71374491,0xb5c0fbcf,0xe9b5dba5,0x3956c25b,0x59f111f1,0x923f82a4,0xab1c5ed5,
    0xd807aa98,0x12835b01,0x243185be,0x550c7dc3,0x72be5d74,0x80deb1fe,0x9bdc06a7,0xc19bf174,
    0xe49b69c1,0xefbe4786,0x0fc19dc6,0x240ca1cc,0x2de92c6f,0x4a7484aa,0x5cb0a9dc,0x76f988da,
    0x983e5152,0xa831c66d,0xb00327c8,0xbf597fc7,0xc6e00bf3,0xd5a79147,0x06ca6351,0x14292967,
    0x27b70a85,0x2e1b2138,0x4d2c6dfc,0x53380d13,0x650a7354,0x766a0abb,0x81c2c92e,0x92722c85,
    0xa2bfe8a1,0xa81a664b,0xc24b8b70,0xc76c51a3,0xd192e819,0xd6990624,0xf40e3585,0x106aa070,
    0x19a4c116,0x1e376c08,0x2748774c,0x34b0bcb5,0x391c0cb3,0x4ed8aa4a,0x5b9cca4f,0x682e6ff3,
    0x748f82ee,0x78a5636f,0x84c87814,0x8cc70208,0x90befffa,0xa4506ceb,0xbef9a3f7,0xc67178f2,
}

local bitBand    = (nativeType(_G.bit32) == "table") and _G.bit32.band    or nil
local bitBxor    = (nativeType(_G.bit32) == "table") and _G.bit32.bxor    or nil
local bitRshift  = (nativeType(_G.bit32) == "table") and _G.bit32.rshift  or nil
local bitRrotate = (nativeType(_G.bit32) == "table") and _G.bit32.rrotate or nil

local function sha256(data)
    if nativeType(data) ~= "string" then nativeError("sha256 expects a string", 2) end
    if nativeType(bitBand) ~= "function" or nativeType(bitBxor) ~= "function"
        or nativeType(bitRshift) ~= "function" or nativeType(bitRrotate) ~= "function" then
        nativeError("SHA-256 requires the Lua bit32 library", 2)
    end

    local band, bxor = bitBand, bitBxor
    local rshift, rrotate = bitRshift, bitRrotate
    local strByte = nativeStrByte
    local K = SHA256_K
    local MOD = 4294967296

    local h1, h2, h3, h4 = 0x6a09e667, 0xbb67ae85, 0x3c6ef372, 0xa54ff53a
    local h5, h6, h7, h8 = 0x510e527f, 0x9b05688c, 0x1f83d9ab, 0x5be0cd19

    local dataLen = #data
    local bitLength = dataLen * 8
    local high = nativeMathFloor(bitLength / MOD)
    local low = bitLength % MOD
    local padding = (56 - ((dataLen + 1) % 64)) % 64

    local padded = data
        .. nativeStrChar(128)
        .. nativeStrRep("\0", padding)
        .. nativeStrChar(
            nativeMathFloor(high / 16777216) % 256,
            nativeMathFloor(high / 65536) % 256,
            nativeMathFloor(high / 256) % 256,
            high % 256,
            nativeMathFloor(low / 16777216) % 256,
            nativeMathFloor(low / 65536) % 256,
            nativeMathFloor(low / 256) % 256,
            low % 256
        )

    local W = {}
    local paddedLen = #padded
    for offset = 1, paddedLen, 64 do
        local p = offset
        for i = 1, 16 do
            local b1, b2, b3, b4 = strByte(padded, p, p + 3)
            W[i] = ((b1 * 256 + b2) * 256 + b3) * 256 + b4
            p = p + 4
        end
        for i = 17, 64 do
            local x = W[i - 15]
            local y = W[i - 2]
            local s0 = bxor(rrotate(x, 7), rrotate(x, 18), rshift(x, 3))
            local s1 = bxor(rrotate(y, 17), rrotate(y, 19), rshift(y, 10))
            W[i] = (W[i - 16] + s0 + W[i - 7] + s1) % MOD
        end

        local a, b, c, d, e, f, g, h = h1, h2, h3, h4, h5, h6, h7, h8
        for i = 1, 64 do
            local S1 = bxor(rrotate(e, 6), rrotate(e, 11), rrotate(e, 25))
            local ch = bxor(g, band(e, bxor(f, g)))
            local t1 = (h + S1 + ch + K[i] + W[i]) % MOD
            local S0 = bxor(rrotate(a, 2), rrotate(a, 13), rrotate(a, 22))
            local maj = bxor(band(a, b), band(a, c), band(b, c))
            local t2 = (S0 + maj) % MOD
            h = g
            g = f
            f = e
            e = (d + t1) % MOD
            d = c
            c = b
            b = a
            a = (t1 + t2) % MOD
        end

        h1 = (h1 + a) % MOD
        h2 = (h2 + b) % MOD
        h3 = (h3 + c) % MOD
        h4 = (h4 + d) % MOD
        h5 = (h5 + e) % MOD
        h6 = (h6 + f) % MOD
        h7 = (h7 + g) % MOD
        h8 = (h8 + h) % MOD
    end

    return nativeStrFormat("%08x%08x%08x%08x%08x%08x%08x%08x",
        h1, h2, h3, h4, h5, h6, h7, h8)
end

local function parseBuildManifest(source)
    if nativeType(source) ~= "string" or #source == 0 or #source > MAX_BUILD_MANIFEST_BYTES then
        return nil, "manifest is empty or exceeds its byte limit"
    end
    if nativeStrFind(source, "\r", 1, true) or nativeStrFind(source, "\0", 1, true) then
        return nil, "manifest contains forbidden control bytes"
    end

    local header = {}
    local files, filesById, filesByPath = {}, {}, {}
    local sawMagic = false
    local lineNumber = 0
    local allowedHeader = {
        product = true, build_id = true, kernel_version = true,
        stage1_version = true, stage1_abi = true, kernel_abi = true,
        component_abi = true, file_count = true,
    }
    local kindLimits = {
        stage1 = MAX_STAGE1_SOURCE_BYTES,
        kernel = 192 * 1024,
        factory = 48 * 1024,
        chunk = 128 * 1024,
    }

    local function integer(text, minimum, maximum)
        if nativeType(text) ~= "string" or not nativeStrMatch(text, "^%d+$") then return nil end
        local value = nativeTonumber(text)
        if nativeType(value) ~= "number" or value ~= value or value == nativeMathHuge
            or value == -nativeMathHuge or value % 1 ~= 0
            or value < minimum or value > maximum then return nil end
        return value
    end

    local function validPath(path)
        if nativeType(path) ~= "string" or nativeStrSub(path, 1, 1) ~= "/"
            or #path < 2 or #path > 160 or nativeStrFind(path, "[%c]")
            or nativeStrFind(path, "\\", 1, true)
            or nativeStrFind(path, "//", 1, true) or nativeStrSub(path, -1) == "/" then return false end
        for segment in nativeStrGmatch(path, "[^/]+") do
            if segment == "." or segment == ".." then return false end
        end
        return true
    end

    for line in nativeStrGmatch(source .. "\n", "(.-)\n") do
        lineNumber = lineNumber + 1
        if line ~= "" then
            if nativeStrFind(line, "[%c]") then
                return nil, "manifest contains control character at line " .. nativeTostring(lineNumber)
            end
            if not sawMagic then
                if line ~= "NYXOS-BUILD-MANIFEST|1" then
                    return nil, "invalid manifest signature line"
                end
                sawMagic = true
            elseif nativeStrSub(line, 1, 5) == "file|" then
                local id, path, kind, abiText, maxText, sizeText, digest, requiresText =
                    nativeStrMatch(line, "^file|([^|]+)|([^|]+)|([^|]+)|([^|]+)|([^|]+)|([^|]+)|([^|]+)|([^|]+)$")
                if not id then return nil, "malformed file record at line " .. nativeTostring(lineNumber) end
                if not nativeStrMatch(id, "^[a-z][a-z0-9_]*$") then
                    return nil, "invalid file id at line " .. nativeTostring(lineNumber)
                end
                if filesById[id] then return nil, "duplicate file id: " .. id end
                if not validPath(path) then return nil, "invalid file path for " .. id end
                if filesByPath[path] then return nil, "duplicate file path: " .. path end
                local maxBytes = integer(maxText, 1, 1024 * 1024)
                local size = integer(sizeText, 1, 1024 * 1024)
                local abi = integer(abiText, 1, 255)
                local kindLimit = kindLimits[kind]
                if not kindLimit then return nil, "unsupported file kind for " .. id end
                if not maxBytes or maxBytes > kindLimit then
                    return nil, "invalid source ceiling for " .. id
                end
                if not size or size > maxBytes then return nil, "invalid source size for " .. id end
                if not abi then return nil, "invalid ABI for " .. id end
                if kind == "stage1" and (id ~= "stage1" or abi ~= EXPECTED_STAGE1_ABI) then
                    return nil, "invalid Stage-1 record: " .. id
                end
                if kind == "kernel" and (id ~= "kernel" or abi ~= EXPECTED_KERNEL_ABI) then
                    return nil, "invalid kernel record: " .. id
                end
                if (kind == "factory" or kind == "chunk") and abi ~= EXPECTED_COMPONENT_ABI then
                    return nil, "component ABI mismatch for " .. id
                end
                if not nativeStrMatch(digest, "^[0-9a-f]+$") or #digest ~= 64 then
                    return nil, "invalid SHA-256 digest for " .. id
                end
                local requires = {}
                if requiresText ~= "-" then
                    if nativeStrSub(requiresText, 1, 1) == "," or nativeStrSub(requiresText, -1) == ","
                        or nativeStrFind(requiresText, ",,", 1, true) then
                        return nil, "malformed dependency list for " .. id
                    end
                    local seen = {}
                    for dependency in nativeStrGmatch(requiresText, "[^,]+") do
                        if not nativeStrMatch(dependency, "^[a-z][a-z0-9_]*$") then
                            return nil, "invalid dependency name for " .. id
                        end
                        if seen[dependency] then return nil, "duplicate dependency " .. dependency .. " for " .. id end
                        seen[dependency] = true
                        requires[#requires + 1] = dependency
                    end
                    if #requires == 0 then
                        return nil, "malformed dependency list for " .. id
                    end
                end
                local record = {
                    id = id, path = path, kind = kind, abi = abi,
                    maxBytes = maxBytes, size = size, sha256 = digest,
                    requires = requires,
                }
                files[#files + 1] = record
                filesById[id] = record
                filesByPath[path] = record
            else
                local key, value = nativeStrMatch(line, "^([a-z0-9_]+)|([^|]+)$")
                if not key or not allowedHeader[key] then
                    return nil, "unknown manifest field at line " .. nativeTostring(lineNumber)
                end
                if header[key] ~= nil then return nil, "duplicate manifest field: " .. key end
                header[key] = value
            end
        end
    end

    if not sawMagic then return nil, "manifest signature is missing" end
    for key in nativePairs(allowedHeader) do
        if header[key] == nil then return nil, "missing manifest field: " .. key end
    end
    if header.product ~= EXPECTED_PRODUCT then return nil, "unsupported manifest product" end
    if header.build_id ~= EXPECTED_BUILD_ID then return nil, "build identifier mismatch" end
    if header.kernel_version ~= EXPECTED_KERNEL_VERSION then return nil, "kernel version mismatch" end
    if header.stage1_version ~= EXPECTED_STAGE1_VERSION then return nil, "Stage-1 version mismatch" end
    if integer(header.stage1_abi, 1, 255) ~= EXPECTED_STAGE1_ABI then return nil, "Stage-1 ABI mismatch" end
    if integer(header.kernel_abi, 1, 255) ~= EXPECTED_KERNEL_ABI then return nil, "kernel ABI mismatch" end
    if integer(header.component_abi, 1, 255) ~= EXPECTED_COMPONENT_ABI then return nil, "component ABI mismatch" end
    local declaredCount = integer(header.file_count, 1, 128)
    if not declaredCount or declaredCount ~= #files then return nil, "manifest file count mismatch" end

    local stage1 = filesById.stage1
    local kernel = filesById.kernel
    if not stage1 or stage1.path ~= STAGE1_PATH or stage1.kind ~= "stage1"
        or stage1.abi ~= EXPECTED_STAGE1_ABI then return nil, "Stage-1 manifest record is invalid" end
    if not kernel or kernel.path ~= KERNEL_PATH or kernel.kind ~= "kernel"
        or kernel.abi ~= EXPECTED_KERNEL_ABI then return nil, "kernel manifest record is invalid" end
    if #stage1.requires ~= 0 then return nil, "Stage-1 must not depend on later boot files" end
    if #kernel.requires ~= 1 or kernel.requires[1] ~= "stage1" then
        return nil, "kernel must declare its Stage-1 dependency"
    end

    local state = {}
    local function visit(id)
        if state[id] == 1 then return false, "dependency cycle at " .. id end
        if state[id] == 2 then return true end
        local record = filesById[id]
        if not record then return false, "unknown dependency: " .. nativeTostring(id) end
        state[id] = 1
        for i = 1, #record.requires do
            local dependency = record.requires[i]
            if not filesById[dependency] then
                return false, id .. " requires missing component " .. dependency
            end
            local ok, err = visit(dependency)
            if not ok then return false, err end
        end
        state[id] = 2
        return true
    end
    for i = 1, #files do
        local ok, err = visit(files[i].id)
        if not ok then return nil, err end
    end

    return {
        schema = 1,
        product = header.product,
        buildId = header.build_id,
        kernelVersion = header.kernel_version,
        stage1Version = header.stage1_version,
        stage1Abi = EXPECTED_STAGE1_ABI,
        kernelAbi = EXPECTED_KERNEL_ABI,
        componentAbi = EXPECTED_COMPONENT_ABI,
        fileCount = #files,
        files = files,
        filesById = filesById,
        filesByPath = filesByPath,
    }
end


local function termSupportsColor(target)
    if nativeType(target) ~= "table" then return false end
    local fn = target.isColor
    if nativeType(fn) ~= "function" then fn = target.isColour end
    if nativeType(fn) ~= "function" then return false end
    local ok, res = nativePcall(fn)
    return ok and res == true
end

local function safeSetBg(target, col, monoFallback)
    if nativeType(target) ~= "table" or nativeType(target.setBackgroundColor) ~= "function" then return end
    local chosen = termSupportsColor(target) and col or (monoFallback or PAL.black)
    nativePcall(target.setBackgroundColor, chosen)
end

local function safeSetFg(target, col, monoFallback)
    if nativeType(target) ~= "table" or nativeType(target.setTextColor) ~= "function" then return end
    local chosen = termSupportsColor(target) and col or (monoFallback or PAL.white)
    nativePcall(target.setTextColor, chosen)
end

local prevTerm = nil
local nativeTerm = nil
do
    local termApi = _G.term
    if nativeType(termApi) == "table" then
        if nativeType(termApi.current) == "function" then
            local ok, value = nativePcall(termApi.current)
            if ok and nativeType(value) == "table" then prevTerm = value end
        end
        if nativeType(termApi.native) == "function" then
            local ok, value = nativePcall(termApi.native)
            if ok and nativeType(value) == "table" then nativeTerm = value end
        end
    end
    if nativeTerm == nil then nativeTerm = prevTerm end
end
local termRedirected = false
local recoveryBannerDrawn = false

local function restoreCraftOSTerm()
    if termRedirected and prevTerm and nativeType(term) == "table" and nativeType(term.redirect) == "function" then
        nativePcall(term.redirect, prevTerm)
        termRedirected = false
        if prevTerm ~= nativeTerm and nativeType(prevTerm.redraw) == "function" then
            nativePcall(prevTerm.redraw)
        end
    end
    if prevTerm then
        safeSetBg(prevTerm, PAL.black, PAL.black)
        safeSetFg(prevTerm, PAL.white, PAL.white)
        if recoveryBannerDrawn and prevTerm == nativeTerm
            and nativeType(prevTerm.setCursorPos) == "function" then
            local okSize, _, h = nativePcall(prevTerm.getSize)
            local targetRow = (okSize and nativeType(h) == "number" and h >= 2) and 2 or 1
            nativePcall(prevTerm.setCursorPos, 1, targetRow)
        end
        recoveryBannerDrawn = false
        if nativeType(prevTerm.setCursorBlink) == "function" then
            nativePcall(prevTerm.setCursorBlink, true)
        end
    end
end

local function bootFail(message)
    restoreCraftOSTerm()
    if nativeType(_G.printError) == "function" then
        local printOK = nativePcall(_G.printError, message)
        if printOK then return end
    end
    if prevTerm and nativeType(prevTerm.write) == "function" then
        nativePcall(prevTerm.write, nativeTostring(message))
    end
end

if nativeType(fs) ~= "table" or nativeType(fs.exists) ~= "function" or nativeType(fs.isDir) ~= "function" then
    bootFail("[BOOT] fs API is unavailable. Staying in CraftOS.")
    return
end

local existsOK, stage1Exists = nativePcall(fs.exists, STAGE1_PATH)
if not existsOK then
    bootFail("[BOOT] Cannot verify " .. STAGE1_PATH .. ": " .. nativeTostring(stage1Exists))
    return
end
if not stage1Exists then
    bootFail("[BOOT] Missing " .. STAGE1_PATH .. ". Staying in CraftOS.")
    return
end

local dirOK, stage1IsDir = nativePcall(fs.isDir, STAGE1_PATH)
if not dirOK or stage1IsDir then
    bootFail("[BOOT] Stage-1 path is not a valid file: " .. STAGE1_PATH)
    return
end

local stage1Src, stage1ReadErr = readBoundedSource(STAGE1_PATH, MAX_STAGE1_SOURCE_BYTES)
if stage1Src == nil then
    bootFail("[BOOT] Cannot read " .. STAGE1_PATH .. ": " .. nativeTostring(stage1ReadErr))
    return
end

local buildManifestSource, buildManifestReadErr = readBoundedSource(
    BUILD_MANIFEST_PATH, MAX_BUILD_MANIFEST_BYTES)

local hostKeys = {}
if nativeType(_G.keys) == "table" then
    for k, v in nativePairs(_G.keys) do
        if nativeType(v) == "number" then
            hostKeys[k] = v
        end
    end
end
local f12Code = hostKeys.f12 or 301

if nativeTerm then
    if nativeType(term) == "table" and nativeType(term.redirect) == "function" and prevTerm ~= nativeTerm then
        nativePcall(term.redirect, nativeTerm)
        termRedirected = true
    end
    safeSetBg(nativeTerm, PAL.black, PAL.black)
    safeSetFg(nativeTerm, PAL.lightGray, PAL.white)
    if nativeType(nativeTerm.setCursorBlink) == "function" then
        nativePcall(nativeTerm.setCursorBlink, false)
    end
    nativePcall(nativeTerm.clear)
    nativePcall(nativeTerm.setCursorPos, 1, 1)
    nativePcall(nativeTerm.write, "NyxOS Stage-0 | F12 / Ctrl+T = CraftOS Recovery...")
    recoveryBannerDrawn = true
end

if nativeType(os) == "table" and nativeType(os.startTimer) == "function"
    and nativeType(os.pullEventRaw) == "function" then
    local timerOK, timer = nativePcall(os.startTimer, RECOVERY_TIMEOUT_SECONDS)
    if timerOK and timer ~= nil then
        while true do
            local ev, p1 = os.pullEventRaw()
            if (ev == "key" and p1 == f12Code) or ev == "terminate" then
                if nativeType(os.cancelTimer) == "function" then
                    nativePcall(os.cancelTimer, timer)
                end
                restoreCraftOSTerm()
                if nativeType(_G.print) == "function" then
                    safeSetFg(prevTerm, PAL.yellow, PAL.white)
                    _G.print("[BOOT] Recovery activated. Returning to CraftOS...")
                    safeSetFg(prevTerm, PAL.white, PAL.white)
                end
                return
            elseif ev == "timer" and p1 == timer then
                break
            end
        end
    end
end

if buildManifestSource == nil then
    bootFail("[BOOT] Build manifest unavailable: " .. nativeTostring(buildManifestReadErr))
    return
end
local manifestDigestOK, manifestDigest = nativePcall(sha256, buildManifestSource)
if not manifestDigestOK then
    bootFail("[BOOT] Cannot hash build manifest: " .. nativeTostring(manifestDigest))
    return
end
if manifestDigest ~= EXPECTED_MANIFEST_SHA256 then
    bootFail("[BOOT] Invalid build manifest SHA-256. Incomplete or corrupt deployment.")
    return
end
local buildManifest, manifestErr = parseBuildManifest(buildManifestSource)
if not buildManifest then
    bootFail("[BOOT] Invalid build manifest: " .. nativeTostring(manifestErr))
    return
end

local stage1Record = buildManifest.filesById.stage1
if #stage1Src ~= stage1Record.size then
    bootFail("[BOOT] Stage-1 size mismatch (" .. nativeTostring(#stage1Src)
        .. " bytes vs expected " .. nativeTostring(stage1Record.size) .. ").")
    return
end
local stage1DigestOK, stage1Digest = nativePcall(sha256, stage1Src)
if not stage1DigestOK then
    bootFail("[BOOT] Cannot hash Stage-1: " .. nativeTostring(stage1Digest))
    return
end
if stage1Digest ~= stage1Record.sha256 then
    bootFail("[BOOT] Stage-1 SHA-256 mismatch. Incomplete or corrupt deployment.")
    return
end
local expectedStage1Marker = nativeStrFormat(
    "-- NYXOS-FILE id=stage1 kind=stage1 abi=%d build=%s",
    stage1Record.abi, buildManifest.buildId)
local stage1SecondLine = nativeStrMatch(stage1Src, "^[^\n]*\n([^\n]*)")
if stage1SecondLine ~= expectedStage1Marker then
    bootFail("[BOOT] Stage-1 NYXOS-FILE header marker mismatch.")
    return
end

local buildContract = {
    manifest = buildManifest,
    manifestSource = buildManifestSource,
    manifestSha256 = manifestDigest,
    sha256 = sha256,
    verified = { stage1 = true },
}

local function cloneLibrary(source)
    if nativeType(source) ~= "table" then return source end
    local copy = {}
    for k, v in nativePairs(source) do copy[k] = v end
    return copy
end

local safeString = cloneLibrary(string)
local safeCoroutine = cloneLibrary(coroutine)
local safeMath = cloneLibrary(math)
local safeBit32 = cloneLibrary(bit32)
local safeUtf8 = cloneLibrary(utf8)

local safeTable = cloneLibrary(table)
if not safeTable.pack then
    safeTable.pack = function(...) return { n = nativeSelect("#", ...), ... } end
end
if not safeTable.unpack then
    safeTable.unpack = _G.unpack
end
local safeTablePack   = safeTable.pack
local safeTableUnpack = safeTable.unpack

local nativeShutdown     = os.shutdown
local nativeReboot       = os.reboot
local nativeStartTimer   = os.startTimer
local nativeCancelTimer  = os.cancelTimer
local nativeTraceback    = (nativeType(_G.debug) == "table") and _G.debug.traceback or nil

local nativeDebugSetHook = (nativeType(_G.debug) == "table") and _G.debug.sethook or nil
local nativeDebugGetInfo = (nativeType(_G.debug) == "table") and _G.debug.getinfo or nil

local function disarmDebugHook()
    if nativeType(nativeDebugSetHook) == "function" then
        nativePcall(nativeDebugSetHook)
    end
end

local function safeShutdown()
    disarmDebugHook()
    return nativeShutdown()
end

local function safeReboot()
    disarmDebugHook()
    return nativeReboot()
end

local hostTerm = {}
if nativeType(nativeTerm) == "table" then
    for k, v in nativePairs(nativeTerm) do
        hostTerm[k] = v
    end
end
if nativeType(_G.term) == "table" then
    for _, m in nativeIpairs({ "nativePaletteColor", "nativePaletteColour", "screenshot" }) do
        if nativeType(_G.term[m]) == "function" and hostTerm[m] == nil then
            hostTerm[m] = _G.term[m]
        end
    end
end

local stage1Term = {}
for k, v in nativePairs(hostTerm) do
    stage1Term[k] = v
end
local stage1Keys = {}
for k, v in nativePairs(hostKeys) do
    stage1Keys[k] = v
end

local hostFs = {}
do
    for k, v in nativePairs(_G.fs) do
        hostFs[k] = v
    end

    local nativeGetDir   = hostFs.getDir
    local nativeGetDrive = hostFs.getDrive
    local nativeCombine  = hostFs.combine
    local nativeExists   = hostFs.exists
    local nativeIsDir    = hostFs.isDir
    local nativeList     = hostFs.list

    if nativeType(nativeGetDir) == "function" and nativeType(nativeGetDrive) == "function" then
        hostFs.isDriveRoot = function(path)
            if nativeType(path) ~= "string" then
                nativeError("bad argument #1 (string expected, got " .. nativeType(path) .. ")", 2)
            end
            local parent = nativeGetDir(path)
            return parent == ".." or nativeGetDrive(path) ~= nativeGetDrive(parent)
        end
    end

    if nativeType(nativeCombine) == "function" and nativeType(nativeExists) == "function"
        and nativeType(nativeIsDir) == "function" and nativeType(nativeList) == "function" then
        hostFs.complete = function(path, location, includeFiles, includeDirs)
            if nativeType(path) ~= "string" then
                nativeError("bad argument #1 (string expected, got " .. nativeType(path) .. ")", 2)
            end
            if nativeType(location) ~= "string" then
                nativeError("bad argument #2 (string expected, got " .. nativeType(location) .. ")", 2)
            end

            local bIncludeFiles = true
            local bIncludeDirs = true
            local bIncludeHidden = false

            local optType = nativeType(includeFiles)
            if optType == "table" then
                if includeFiles.include_files ~= nil then
                    if nativeType(includeFiles.include_files) ~= "boolean" then
                        nativeError("bad field 'include_files' (boolean expected, got " .. nativeType(includeFiles.include_files) .. ")", 2)
                    end
                    bIncludeFiles = includeFiles.include_files
                end
                if includeFiles.include_dirs ~= nil then
                    if nativeType(includeFiles.include_dirs) ~= "boolean" then
                        nativeError("bad field 'include_dirs' (boolean expected, got " .. nativeType(includeFiles.include_dirs) .. ")", 2)
                    end
                    bIncludeDirs = includeFiles.include_dirs
                end
                if includeFiles.include_hidden ~= nil then
                    if nativeType(includeFiles.include_hidden) ~= "boolean" then
                        nativeError("bad field 'include_hidden' (boolean expected, got " .. nativeType(includeFiles.include_hidden) .. ")", 2)
                    end
                    bIncludeHidden = includeFiles.include_hidden
                end
            elseif optType == "boolean" or optType == "nil" then
                if optType == "boolean" then bIncludeFiles = includeFiles end
                local dirOptType = nativeType(includeDirs)
                if dirOptType ~= "boolean" and dirOptType ~= "nil" then
                    nativeError("bad argument #4 (boolean expected, got " .. dirOptType .. ")", 2)
                end
                if dirOptType == "boolean" then bIncludeDirs = includeDirs end
            else
                nativeError("bad argument #3 (boolean or table expected, got " .. optType .. ")", 2)
            end

            local dir, start = nativeStrMatch(path, "^(.*/)(.*)$")
            if not dir then
                dir, start = "", path
            end

            local okCombine, searchDir = nativePcall(nativeCombine, location, dir)
            if not okCombine or nativeType(searchDir) ~= "string" then return {} end

            local okExists, exists = nativePcall(nativeExists, searchDir)
            if not okExists or not exists then return {} end

            local okDir, isDir = nativePcall(nativeIsDir, searchDir)
            if not okDir or not isDir then return {} end

            local okList, files = nativePcall(nativeList, searchDir)
            if not okList or nativeType(files) ~= "table" then return {} end

            local results = {}
            local startLen = #start
            local showHidden = bIncludeHidden or (nativeStrSub(start, 1, 1) == ".")
            for i = 1, #files do
                local file = files[i]
                if nativeType(file) == "string"
                    and (showHidden or nativeStrSub(file, 1, 1) ~= ".")
                    and #file >= startLen
                    and nativeStrSub(file, 1, startLen) == start then
                    local suffix = nativeStrSub(file, startLen + 1)
                    local okFull, fullPath = nativePcall(nativeCombine, searchDir, file)
                    local okSubDir, subIsDir = false, false
                    if okFull and nativeType(fullPath) == "string" then
                        okSubDir, subIsDir = nativePcall(nativeIsDir, fullPath)
                    end
                    if okSubDir and subIsDir then
                        results[#results + 1] = suffix .. "/"
                        if bIncludeDirs and #suffix > 0 then
                            results[#results + 1] = suffix
                        end
                    elseif bIncludeFiles and #suffix > 0 then
                        results[#results + 1] = suffix
                    end
                end
            end
            return results
        end
    else
        hostFs.complete = nil
    end
end

local hostRedstone = nil
do
    local rawRedstone = _G.redstone or _G.rs
    if nativeType(rawRedstone) == "table" then
        hostRedstone = {}
        for k, v in nativePairs(rawRedstone) do
            hostRedstone[k] = v
        end
    end
end

local hostPeripheral = nil
local hostPeripheralGlobal = nil
local hostPeripheralRsShim = nil
do
    local rawPeripheral = _G.peripheral
    if nativeType(rawPeripheral) == "table" then
        hostPeripheralGlobal = {}
        for k, v in nativePairs(rawPeripheral) do
            hostPeripheralGlobal[k] = v
        end
        local DEFAULT_SIDES = { "top", "bottom", "left", "right", "front", "back" }
        local nativeGetSides = (hostRedstone and nativeType(hostRedstone.getSides) == "function")
            and hostRedstone.getSides or nil

        local function safeGetSides()
            if nativeGetSides then
                local ok, sides = nativePcall(nativeGetSides)
                if ok and nativeType(sides) == "table" and #sides > 0 then
                    local copy = {}
                    for i = 1, #sides do
                        if nativeType(sides[i]) ~= "string" then
                            copy = nil
                            break
                        end
                        copy[i] = sides[i]
                    end
                    if copy and #copy > 0 then return copy end
                end
            end
            local copy = {}
            for i = 1, #DEFAULT_SIDES do copy[i] = DEFAULT_SIDES[i] end
            return copy
        end

        local peripheralEnvDepth = 0
        local savedPeripheralRs = nil
        local savedPeripheralRedstone = nil
        local peripheralRsShim = {}
        if nativeType(hostRedstone) == "table" then
            for k, v in nativePairs(hostRedstone) do
                peripheralRsShim[k] = v
            end
        end
        peripheralRsShim.getSides = safeGetSides
        hostPeripheralRsShim = peripheralRsShim

        local function invokeWithPeripheralEnv(fn, ...)
            if peripheralEnvDepth == 0 then
                savedPeripheralRs = _G.rs
                savedPeripheralRedstone = _G.redstone
                _G.rs = peripheralRsShim
                _G.redstone = peripheralRsShim
            end
            peripheralEnvDepth = peripheralEnvDepth + 1

            local results = safeTablePack(nativePcall(fn, ...))

            peripheralEnvDepth = peripheralEnvDepth - 1
            if peripheralEnvDepth == 0 then
                _G.rs = savedPeripheralRs
                _G.redstone = savedPeripheralRedstone
                savedPeripheralRs = nil
                savedPeripheralRedstone = nil
            end

            if not results[1] then
                nativeError(results[2], 2)
            end
            return safeTableUnpack(results, 2, results.n)
        end

        local function wrapPeripheralObject(obj)
            if nativeType(obj) ~= "table" then return obj end
            for k, v in nativePairs(obj) do
                if nativeType(v) == "function" then
                    obj[k] = function(...)
                        return invokeWithPeripheralEnv(v, ...)
                    end
                end
            end
            return obj
        end

        hostPeripheral = {}
        for k, v in nativePairs(rawPeripheral) do
            if nativeType(v) == "function" then
                if k == "wrap" then
                    hostPeripheral[k] = function(...)
                        local wrapped = invokeWithPeripheralEnv(v, ...)
                        return wrapPeripheralObject(wrapped)
                    end
                elseif k == "find" then
                    hostPeripheral[k] = function(...)
                        local results = safeTablePack(invokeWithPeripheralEnv(v, ...))
                        for i = 1, results.n do
                            if nativeType(results[i]) == "table" then
                                wrapPeripheralObject(results[i])
                            end
                        end
                        return safeTableUnpack(results, 1, results.n)
                    end
                else
                    hostPeripheral[k] = function(...)
                        return invokeWithPeripheralEnv(v, ...)
                    end
                end
            else
                hostPeripheral[k] = v
            end
        end
    end
end

local hostHttp = nil
if nativeType(_G.http) == "table" then
    hostHttp = {}
    for _, m in nativeIpairs({ "request", "checkURLAsync", "websocketAsync", "addListener", "removeListener" }) do
        if nativeType(_G.http[m]) == "function" then
            hostHttp[m] = _G.http[m]
        end
    end
end

local hostTurtle = nil
if nativeType(_G.turtle) == "table" then
    hostTurtle = {}
    local turtleSource = (nativeType(_G.turtle.native) == "table") and _G.turtle.native or _G.turtle
    for k, v in nativePairs(turtleSource) do
        if k ~= "native" and nativeType(v) == "function" then
            hostTurtle[k] = v
        end
    end
end

local hostPocket = nil
if nativeType(_G.pocket) == "table" then
    hostPocket = {}
    for k, v in nativePairs(_G.pocket) do hostPocket[k] = v end
end

local hostPeriphemu = nil
if nativeType(_G.periphemu) == "table" then
    hostPeriphemu = {}
    for k, v in nativePairs(_G.periphemu) do hostPeriphemu[k] = v end
end

local host = {
    hostInfo = (_HOST or "ComputerCraft") .. " (NyxOS-UnBIOS)",
    version = _VERSION or "Lua 5.2",
    traceback = nativeTraceback,
    debugSetHook = nativeDebugSetHook,
    debugGetInfo = nativeDebugGetInfo,
    keys = stage1Keys,
    term = stage1Term,
    fs = hostFs,
    peripheral = hostPeripheral,
    redstone = hostRedstone,
    turtle = hostTurtle,
    pocket = hostPocket,
    http = hostHttp,
    periphemu = hostPeriphemu,
    os = {
        clock = os.clock,
        epoch = os.epoch,
        day = os.day,
        time = os.time,
        date = os.date,
        startTimer = nativeStartTimer,
        cancelTimer = nativeCancelTimer,
        setAlarm = os.setAlarm,
        cancelAlarm = os.cancelAlarm,
        queueEvent = os.queueEvent,
        getComputerID = os.getComputerID,
        getComputerLabel = os.getComputerLabel,
        setComputerLabel = os.setComputerLabel,
        shutdown = safeShutdown,
        reboot = safeReboot,
    },
    buildContract = buildContract,
}

local luaBase = {
    _VERSION = _VERSION,
    assert = assert, error = nativeError, ipairs = nativeIpairs, next = next,
    pairs = nativePairs, pcall = nativePcall, xpcall = nativeXpcall, rawequal = rawequal,
    rawget = rawget, rawlen = rawlen, rawset = rawset, select = nativeSelect,
    getmetatable = getmetatable, setmetatable = setmetatable,
    tonumber = nativeTonumber, tostring = nativeTostring, type = nativeType, load = nativeLoad,
    coroutine = safeCoroutine, string = safeString, table = safeTable, math = safeMath,
    bit32 = safeBit32, utf8 = safeUtf8,
}

local stage1Env = {}
for k, v in nativePairs(luaBase) do stage1Env[k] = v end
stage1Env._G = stage1Env
stage1Env._HOST = host.hostInfo

local function stage1Load(chunk, chunkName, mode, env)
    if env == nil then env = stage1Env end
    return nativeLoad(chunk, chunkName, mode, env)
end
luaBase.load = stage1Load
stage1Env.load = stage1Load

local stage1Fn, compileErr = nativeLoad(stage1Src, "@" .. STAGE1_PATH, "t", stage1Env)
if not stage1Fn then
    bootFail("[BOOT] Stage-1 syntax error:\n" .. nativeTostring(compileErr))
    return
end

local function stage0Panic(title, err)
    disarmDebugHook()

    if nativeType(hostTerm.setGraphicsMode) == "function" then
        nativePcall(hostTerm.setGraphicsMode, 0)
    end
    if nativeType(hostTerm.setFrozen) == "function" then
        nativePcall(hostTerm.setFrozen, false)
    end

    if nativeType(hostTerm.setPaletteColor) == "function"
        and nativeType(hostTerm.nativePaletteColor) == "function" then
        for _, col in nativeIpairs({ PAL.black, PAL.white, PAL.lightGray, PAL.red, PAL.yellow }) do
            local okPal, r, g, b = nativePcall(hostTerm.nativePaletteColor, col)
            if okPal and r then nativePcall(hostTerm.setPaletteColor, col, r, g, b) end
        end
    end

    local okSize, w, h = nativePcall(hostTerm.getSize)
    w = (okSize and nativeType(w) == "number" and w >= 1) and nativeMathFloor(w) or 51
    h = (okSize and nativeType(h) == "number" and h >= 1) and nativeMathFloor(h) or 19

    if nativeType(hostTerm.setCursorBlink) == "function" then
        nativePcall(hostTerm.setCursorBlink, false)
    end
    safeSetBg(hostTerm, PAL.black, PAL.black)
    safeSetFg(hostTerm, PAL.white, PAL.white)
    nativePcall(hostTerm.clear)

    safeSetFg(hostTerm, PAL.red, PAL.white)
    nativePcall(hostTerm.setCursorPos, 1, 1)
    nativePcall(hostTerm.write, nativeStrSub("NYXOS STAGE-0 PANIC: " .. nativeTostring(title), 1, w))

    local rawText = safeErrorText(err)
    if rawText == "" then rawText = "(no error message)" end
    if #rawText > MAX_PANIC_ERROR_BYTES then
        rawText = nativeStrSub(rawText, 1, MAX_PANIC_ERROR_BYTES - 3) .. "..."
    end
    rawText = nativeStrGsub(rawText, "\r", "")
    rawText = nativeStrGsub(rawText, "\t", "  ")
    rawText = nativeStrGsub(rawText, "[%z\1-\8\11\12\14-\31\127]", "?")

    local maxBodyLines = h - 4
    if maxBodyLines < 1 then maxBodyLines = 1 end
    local lines = {}
    local truncated = false

    local function utf8SequenceLength(text, position, length)
        local first = nativeStrByte(text, position)
        if first < 0x80 then return 1 end

        local count
        if first >= 0xC2 and first <= 0xDF then
            count = 2
        elseif first >= 0xE0 and first <= 0xEF then
            count = 3
        elseif first >= 0xF0 and first <= 0xF4 then
            count = 4
        else
            return 0
        end

        if position + count - 1 > length then return 0 end
        local second = nativeStrByte(text, position + 1)
        if second < 0x80 or second > 0xBF then return 0 end
        if first == 0xE0 and second < 0xA0 then return 0 end
        if first == 0xED and second > 0x9F then return 0 end
        if first == 0xF0 and second < 0x90 then return 0 end
        if first == 0xF4 and second > 0x8F then return 0 end

        if count >= 3 then
            local third = nativeStrByte(text, position + 2)
            if third < 0x80 or third > 0xBF then return 0 end
        end
        if count == 4 then
            local fourth = nativeStrByte(text, position + 3)
            if fourth < 0x80 or fourth > 0xBF then return 0 end
        end
        return count
    end

    local function appendWrappedLine(rawLine)
        local length = #rawLine
        if length == 0 then
            if #lines >= maxBodyLines then
                truncated = true
            else
                lines[#lines + 1] = ""
            end
            return
        end

        local position = 1
        while position <= length do
            if #lines >= maxBodyLines then
                truncated = true
                return
            end

            local fragments = {}
            local cells = 0
            while position <= length and cells < w do
                local sequenceLength = utf8SequenceLength(rawLine, position, length)
                if sequenceLength == 0 then
                    fragments[#fragments + 1] = "?"
                    position = position + 1
                else
                    fragments[#fragments + 1] = nativeStrSub(
                        rawLine, position, position + sequenceLength - 1)
                    position = position + sequenceLength
                end
                cells = cells + 1
            end
            lines[#lines + 1] = nativeTableConcat(fragments)
        end
    end

    for rawLine in nativeStrGmatch(rawText .. "\n", "(.-)\n") do
        if #lines >= maxBodyLines then
            truncated = true
            break
        end
        appendWrappedLine(rawLine)
        if truncated then break end
    end

    safeSetFg(hostTerm, PAL.white, PAL.white)
    for i = 1, #lines do
        local lineText = lines[i]
        if i == maxBodyLines and truncated then
            lineText = (w >= 4)
                and (nativeStrSub(lineText, 1, w - 3) .. "...")
                or nativeStrSub(lineText, 1, w)
        end
        nativePcall(hostTerm.setCursorPos, 1, 2 + i)
        nativePcall(hostTerm.write, lineText)
    end

    safeSetFg(hostTerm, PAL.yellow, PAL.white)
    nativePcall(hostTerm.setCursorPos, 1, h)
    local footer = (w >= 45)
        and ("R = Reboot | Any other key = Shutdown (" .. nativeTostring(PANIC_TIMEOUT_SECONDS) .. "s)")
        or "R:Reboot | Key:Off"
    nativePcall(hostTerm.write, nativeStrSub(footer, 1, w))

    local rCode = hostKeys.r or 82
    local okTimer, panicTimer = nativePcall(nativeStartTimer, PANIC_TIMEOUT_SECONDS)
    if not okTimer then panicTimer = nil end

    while true do
        local yieldOK, ev, p1, p2 = nativePcall(nativeCoroYield)
        if not yieldOK then
            break
        end
        if ev == "key" and not p2 then
            if panicTimer ~= nil then nativePcall(nativeCancelTimer, panicTimer) end
            if p1 == rCode then
                return safeReboot()
            end
            return safeShutdown()
        elseif ev == "terminate" then
            if panicTimer ~= nil then nativePcall(nativeCancelTimer, panicTimer) end
            return safeShutdown()
        elseif ev == "timer" and panicTimer ~= nil and p1 == panicTimer then
            break
        end
    end

    return safeShutdown()
end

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

local function noop() end

_G.printError = noop
_G.print = noop
_G.write = noop
_G.os.pullEventRaw = tlcoAbort
_G.os.pullEvent = tlcoAbort
_G.os.run = tlcoAbort

local tlcoExecuted = false
_G.os.shutdown = function()
    if tlcoExecuted then
        return safeShutdown()
    end
    tlcoExecuted = true

    local toDelete = {}
    for k in nativePairs(_G) do
        if not keptGlobals[k] then
            toDelete[#toDelete + 1] = k
        end
    end
    for i = 1, #toDelete do
        _G[toDelete[i]] = nil
    end

    if hostPeripheralGlobal then
        _G.peripheral = hostPeripheralGlobal
    end
    if hostPeripheralRsShim then
        _G.rs = hostPeripheralRsShim
        _G.redstone = hostPeripheralRsShim
    end

    _G._HOST = host.hostInfo

    local ok, err = nativeXpcall(function()
        return stage1Fn(host, luaBase)
    end, function(e)
        disarmDebugHook()
        local msg = safeErrorText(e)
        if nativeType(nativeTraceback) == "function" then
            local tbOK, tb = nativePcall(nativeTraceback, msg, 2)
            if tbOK and nativeType(tb) == "string" then
                return tb
            end
        end
        return msg
    end)

    if not ok then
        return stage0Panic("Stage-1 fatal error", err)
    end

    return stage0Panic("Stage-1 exited unexpectedly", "Bootloader returned control to Stage-0 without shutdown or reboot.")
end

host.os.queueEvent("nyxos_tlco_boot")
