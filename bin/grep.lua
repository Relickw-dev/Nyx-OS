-- /bin/grep.lua | Filtru Unix complet pentru NyxOS (pipe + fisiere + -i -v -n -c)
local sys = ...
local rawArgs = { select(2, ...) }

local opts = {
    ignoreCase = false,
    invert     = false,
    lineNum    = false,
    countOnly  = false,
}

local pattern = nil
local files = {}
local stopFlags = false

for _, a in ipairs(rawArgs) do
    if not stopFlags and a == "--" then
        stopFlags = true
    elseif not stopFlags and a:sub(1, 1) == "-" and #a > 1 then
        for i = 2, #a do
            local flag = a:sub(i, i)
            if flag == "i" then opts.ignoreCase = true
            elseif flag == "v" then opts.invert = true
            elseif flag == "n" then opts.lineNum = true
            elseif flag == "c" then opts.countOnly = true
            else
                sys.io.err("grep: unknown flag '-" .. flag .. "'")
                sys.proc.exit(2)
            end
        end
    elseif not pattern then
        pattern = a
    else
        files[#files + 1] = a
    end
end

if not pattern then
    sys.io.err("Usage: grep [-ivnc] <pattern> [file...]")
    sys.proc.exit(2)
end

local needle = opts.ignoreCase and pattern:lower() or pattern
local totalMatches = 0
local multiFile = #files > 1
local isTTY = sys.io.isTTY()
local hadError = false
local stopOutput = false

local function safeWrite(fn, ...)
    local callOK, ok, err = pcall(fn, ...)
    if not callOK then
        stopOutput = true
        sys.io.err("grep: write error: " .. tostring(ok))
        hadError = true
        return false
    end
    if ok == false then
        stopOutput = true
        if err ~= "Broken pipe" then
            sys.io.err("grep: write error: " .. tostring(err or "failed"))
            hadError = true
        end
        return false
    end
    return true
end

local function scanSource(readLineFn, label)
    local lineNo = 0
    local fileMatches = 0

    while not stopOutput do
        local readOK, line, readErr = pcall(readLineFn)
        if not readOK then
            sys.io.err("grep: " .. tostring(label or "stdin") .. ": read error: " .. tostring(line))
            hadError = true
            break
        end
        if line == nil then
            if readErr ~= nil then
                sys.io.err("grep: " .. tostring(label or "stdin") .. ": read error: " .. tostring(readErr))
                hadError = true
            end
            break
        end
        if type(line) ~= "string" then
            sys.io.err("grep: " .. tostring(label or "stdin") .. ": read() returned " .. type(line))
            hadError = true
            break
        end
        line = line:gsub("\r$", "")
        lineNo = lineNo + 1

        local hay = opts.ignoreCase and line:lower() or line
        local matched = hay:find(needle, 1, true) ~= nil
        if opts.invert then matched = not matched end

        if matched then
            fileMatches = fileMatches + 1
            totalMatches = totalMatches + 1
            if not opts.countOnly then
                local prefix = ""
                if multiFile and label then
                    prefix = prefix .. label .. ":"
                end
                if opts.lineNum then
                    prefix = prefix .. tostring(lineNo) .. ":"
                end
                if isTTY and #prefix > 0 then
                    if not safeWrite(sys.io.write, prefix, "9") then break end
                    if not safeWrite(sys.io.writeLine, line, "0") then break end
                else
                    if not safeWrite(sys.io.writeLine, prefix .. line) then break end
                end
            end
        end
    end

    if opts.countOnly and not stopOutput then
        local out = (multiFile and label) and (label .. ":" .. fileMatches) or tostring(fileMatches)
        safeWrite(sys.io.writeLine, out)
    end
end

if #files > 0 then
    for _, path in ipairs(files) do
        if stopOutput then break end
        if sys.fs.exists(path) and sys.fs.isDir(path) then
            sys.io.err("grep: " .. path .. ": Is a directory")
            hadError = true
        else
            local h, err = sys.fs.open(path, "r")
            if not h then
                sys.io.err("grep: " .. path .. ": " .. tostring(err or "cannot open"))
                hadError = true
            else
                scanSource(function() return h.readLine() end, path)
                local closeOK, closeResult, closeErr = pcall(function() return h.close() end)
                if not closeOK or closeResult == false then
                    sys.io.err("grep: " .. path .. ": close error: "
                        .. tostring(closeOK and closeErr or closeResult))
                    hadError = true
                end
            end
        end
    end
else
    scanSource(function() return sys.io.readLine() end, nil)
end

if hadError then
    sys.proc.exit(2)
end
sys.proc.exit(totalMatches > 0 and 0 or 1)
