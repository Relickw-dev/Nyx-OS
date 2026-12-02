-- /lib/tty_policy.lua | Foreground TTY Group Policy v1.0.0


local Policy = {}

local function validPid(value)
    return type(value) == "number" and value == value
        and value ~= math.huge and value ~= -math.huge
        and value >= 1 and value % 1 == 0
end

local function validateOptions(options)
    if type(options) ~= "table" or getmetatable(options) ~= nil then
        return false, "TTY policy options must be a plain table"
    end
    if not validPid(options.ttyId) or options.ttyId > 4 then
        return false, "Invalid TTY id"
    end
    if not validPid(options.callerPid) then
        return false, "Invalid caller PID"
    end
    if not validPid(options.foregroundPid) then
        return false, "Invalid foreground PID"
    end
    if not validPid(options.currentTty) or options.currentTty > 4 then
        return false, "Invalid current TTY id"
    end
    if type(options.isDirectChild) ~= "function" then
        return false, "Direct-child validator is required"
    end
    local maxGroupSize = options.maxGroupSize
    if maxGroupSize == nil then maxGroupSize = 64 end
    if not validPid(maxGroupSize) or maxGroupSize > 256 then
        return false, "Invalid maximum foreground group size"
    end
    return true, maxGroupSize
end

function Policy.normalizeForegroundGroup(options)
    local valid, maxGroupSize = validateOptions(options)
    if not valid then return nil, maxGroupSize end

    local members = {}
    local rawGroup = options.groupPids
    if rawGroup == nil then
        members[1] = options.foregroundPid
    else
        if type(rawGroup) ~= "table" or getmetatable(rawGroup) ~= nil then
            return nil, "Foreground group must be a plain array"
        end

        if next(rawGroup) == nil then
            members[1] = options.foregroundPid
        else
            local count, maximum = 0, 0
            for key in next, rawGroup do
                if type(key) ~= "number" or key < 1 or key % 1 ~= 0 then
                    return nil, "Foreground group must be a contiguous array"
                end
                count = count + 1
                if count > maxGroupSize then
                    return nil, "Foreground group exceeds maximum size of "
                        .. tostring(maxGroupSize)
                end
                if key > maximum then maximum = key end
            end
            if count == 0 or maximum ~= count then
                return nil, "Foreground group must contain 1 to "
                    .. tostring(maxGroupSize) .. " contiguous PIDs"
            end
            for index = 1, count do members[index] = rawGroup[index] end
        end
    end

    local seen = {}
    local containsForeground = false
    for index = 1, #members do
        local targetPid = members[index]
        if not validPid(targetPid) then
            return nil, "Invalid PID in foreground group at index " .. tostring(index)
        end
        if seen[targetPid] then
            return nil, "Duplicate PID in foreground group: " .. tostring(targetPid)
        end
        seen[targetPid] = true
        if targetPid == options.foregroundPid then containsForeground = true end

        if targetPid == options.callerPid then
            if options.currentTty ~= options.ttyId then
                return nil, "Foreground caller belongs to another TTY"
            end
        else
            local checkOK, isChild, childErr = pcall(
                options.isDirectChild, targetPid, options.ttyId)
            if not checkOK then
                return nil, "Cannot verify foreground child PID " .. tostring(targetPid)
                    .. ": " .. tostring(isChild)
            end
            if isChild ~= true then
                return nil, childErr or ("Foreground PID " .. tostring(targetPid)
                    .. " must be the caller or a direct child on this TTY")
            end
        end
    end

    if not containsForeground then
        return nil, "Foreground PID must be a member of its foreground group"
    end
    return members
end

return Policy
