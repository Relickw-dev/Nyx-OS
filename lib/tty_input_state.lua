-- /lib/tty_input_state.lua | TTY input state and foreground ownership v1.0.0


local InputState = {
    version = "1.0.0",
    apiVersion = 1,
}

local MAX_TRACKED_KEYS = 128

local function validKeyCode(value)
    return type(value) == "number" and value == value
        and value ~= math.huge and value ~= -math.huge
        and value % 1 == 0
end

local function validPid(value)
    return type(value) == "number" and value == value
        and value ~= math.huge and value ~= -math.huge
        and value % 1 == 0 and value > 0
end

local function copyModifiers(value)
    return {
        ctrl = value.ctrl == true,
        alt = value.alt == true,
        shift = value.shift == true,
        altGrCandidate = value.altGrCandidate == true,
    }
end

local function validModifierKey(keys, name)
    local value = keys[name]
    if value == nil then return nil end
    if not validKeyCode(value) then
        return nil, "Invalid key code for modifier '" .. name .. "'"
    end
    return value
end

function InputState.create(keys, options)
    if type(keys) ~= "table" then return nil, "A key-code table is required" end
    if options ~= nil and type(options) ~= "table" then
        return nil, "TTY input state options must be a table"
    end
    options = options or {}
    for key in pairs(options) do
        if key ~= "maxTrackedKeys" then
            return nil, "Unsupported TTY input state option '" .. tostring(key) .. "'"
        end
    end

    local maxTrackedKeys = options.maxTrackedKeys or MAX_TRACKED_KEYS
    if not validKeyCode(maxTrackedKeys) or maxTrackedKeys < 1 or maxTrackedKeys > 512 then
        return nil, "maxTrackedKeys must be an integer between 1 and 512"
    end

    local modifierCodes = {}
    local modifierNames = {
        "leftCtrl", "rightCtrl", "leftAlt", "rightAlt",
        "leftShift", "rightShift",
    }
    for index = 1, #modifierNames do
        local name = modifierNames[index]
        local value, err = validModifierKey(keys, name)
        if err then return nil, err end
        if value ~= nil then
            if modifierCodes[value] ~= nil then
                return nil, "Duplicate modifier key code for '" .. name
                    .. "' and '" .. modifierCodes[value] .. "'"
            end
            modifierCodes[value] = name
        end
    end

    local leftCtrl, rightCtrl = false, false
    local leftAlt, rightAlt = false, false
    local leftShift, rightShift = false, false
    local ctrlUsed = false
    local pressedRoutes = {}
    local pressedCount = 0
    local pendingChar = nil
    local lastKeyEvent = nil

    local methods = {}

    local function getModifiers()
        local ctrl = leftCtrl or rightCtrl
        local alt = leftAlt or rightAlt
        local shift = leftShift or rightShift
        return {
            ctrl = ctrl,
            alt = alt,
            shift = shift,
            altGrCandidate = ctrl and alt,
        }
    end

    local function setModifier(name, value)
        if name == "leftCtrl" then leftCtrl = value
        elseif name == "rightCtrl" then rightCtrl = value
        elseif name == "leftAlt" then leftAlt = value
        elseif name == "rightAlt" then rightAlt = value
        elseif name == "leftShift" then leftShift = value
        elseif name == "rightShift" then rightShift = value end
    end

    local function isCtrlDown()
        return leftCtrl or rightCtrl
    end

    local function isAltDown()
        return leftAlt or rightAlt
    end

    local function copyRoute(route)
        if type(route) ~= "table" then return nil end
        return {
            targetPid = route.targetPid,
            suppressed = route.suppressed == true,
            keyCode = route.keyCode,
            repeated = route.repeated == true,
            modifiers = copyModifiers(route.modifiers or {}),
        }
    end

    function methods:beginEvent(eventName)
        if type(eventName) ~= "string" then
            pendingChar = nil
            lastKeyEvent = nil
            return nil
        end
        lastKeyEvent = nil
        if eventName == "char" then
            local pair = pendingChar
            pendingChar = nil
            return copyRoute(pair)
        end
        pendingChar = nil
        return nil
    end

    function methods:keyDown(keyCode, repeated)
        lastKeyEvent = nil
        pendingChar = {
            targetPid = nil,
            suppressed = true,
            modifiers = copyModifiers(getModifiers()),
        }
        if not validKeyCode(keyCode) then
            return nil, "keyDown requires an integer key code"
        end
        if type(repeated) ~= "boolean" then
            return nil, "keyDown requires a boolean repeat flag"
        end

        local modifierName = modifierCodes[keyCode]
        if modifierName then
            local wasCtrl = isCtrlDown()
            if not repeated then setModifier(modifierName, true) end

            if modifierName == "leftCtrl" or modifierName == "rightCtrl" then
                if not wasCtrl and isCtrlDown() then ctrlUsed = false end
                if isAltDown() then ctrlUsed = true end
            elseif modifierName == "leftAlt" or modifierName == "rightAlt" then
                if isCtrlDown() then ctrlUsed = true end
            elseif modifierName == "leftShift" or modifierName == "rightShift" then
                if isCtrlDown() then ctrlUsed = true end
            end

            return {
                kind = "modifier",
                keyCode = keyCode,
                repeated = repeated,
                modifiers = copyModifiers(getModifiers()),
            }
        end

        if isCtrlDown() then ctrlUsed = true end
        local info = {
            kind = "key",
            keyCode = keyCode,
            repeated = repeated,
            modifiers = copyModifiers(getModifiers()),
            token = {},
        }
        lastKeyEvent = info
        return {
            kind = info.kind,
            keyCode = info.keyCode,
            repeated = info.repeated,
            modifiers = copyModifiers(info.modifiers),
            token = info.token,
        }
    end

    function methods:bindKeyRoute(keyInfo, targetPid, suppressed)
        if type(keyInfo) ~= "table" or type(lastKeyEvent) ~= "table"
            or keyInfo.token ~= lastKeyEvent.token then
            return nil, "bindKeyRoute requires the most recent non-modifier keyDown result"
        end
        if targetPid ~= nil and not validPid(targetPid) then
            return nil, "Key route target PID must be a positive integer or nil"
        end
        if suppressed ~= nil and type(suppressed) ~= "boolean" then
            return nil, "Key route suppressed flag must be boolean"
        end

        local code = lastKeyEvent.keyCode
        local repeated = lastKeyEvent.repeated
        local route

        if repeated then
            route = pressedRoutes[code]
            if route then
                if suppressed == true then
                    route.suppressed = true
                    route.targetPid = nil
                end
            else
                route = {
                    targetPid = nil,
                    suppressed = true,
                    keyCode = code,
                    repeated = false,
                    modifiers = copyModifiers(lastKeyEvent.modifiers),
                }
            end
        else
            local existing = pressedRoutes[code]
            if existing then
                route = existing
                if suppressed == true then
                    route.suppressed = true
                    route.targetPid = nil
                end
            elseif pressedCount >= maxTrackedKeys then
                route = {
                    targetPid = nil,
                    suppressed = true,
                    keyCode = code,
                    repeated = false,
                    modifiers = copyModifiers(lastKeyEvent.modifiers),
                }
            else
                route = {
                    targetPid = targetPid,
                    suppressed = suppressed == true or targetPid == nil,
                    keyCode = code,
                    repeated = false,
                    modifiers = copyModifiers(lastKeyEvent.modifiers),
                }
                if route.suppressed then route.targetPid = nil end
                pressedCount = pressedCount + 1
                pressedRoutes[code] = route
            end
        end

        local result = copyRoute(route)
        result.repeated = repeated
        result.modifiers = copyModifiers(lastKeyEvent.modifiers)
        pendingChar = result and copyRoute(result) or nil
        lastKeyEvent = nil
        return result
    end

    function methods:keyUp(keyCode)
        pendingChar = nil
        lastKeyEvent = nil
        if not validKeyCode(keyCode) then
            return nil, "keyUp requires an integer key code"
        end

        local route = pressedRoutes[keyCode]
        if route then
            pressedRoutes[keyCode] = nil
            pressedCount = math.max(0, pressedCount - 1)
        end

        local modifierName = modifierCodes[keyCode]
        if modifierName then
            local wasCtrl = isCtrlDown()
            setModifier(modifierName, false)
            local ctrlNow = isCtrlDown()
            local ctrlMenu = false
            if wasCtrl and not ctrlNow then
                ctrlMenu = not ctrlUsed and not isAltDown()
                ctrlUsed = false
            end
            return {
                ctrlMenu = ctrlMenu,
                modifiers = copyModifiers(getModifiers()),
            }
        end

        return {
            ctrlMenu = false,
            modifiers = copyModifiers(getModifiers()),
        }
    end

    function methods:noteCharacterInput()
        if isCtrlDown() and not isAltDown() then ctrlUsed = true end
    end

    function methods:notePaste()
        pendingChar = nil
        lastKeyEvent = nil
        if isCtrlDown() and not isAltDown() then ctrlUsed = true end
    end

    function methods:getModifiers()
        return copyModifiers(getModifiers())
    end

    function methods:metadataForKey(keyInfo)
        if type(keyInfo) ~= "table" or type(keyInfo.modifiers) ~= "table" then
            return nil, "metadataForKey requires a keyDown result"
        end
        return {
            version = 1,
            modifiers = copyModifiers(keyInfo.modifiers),
        }
    end

    function methods:metadataForChar(pair)
        local modifiers = type(pair) == "table" and pair.modifiers or getModifiers()
        local metadata = {
            version = 1,
            modifiers = copyModifiers(modifiers or {}),
        }
        if type(pair) == "table" and validKeyCode(pair.keyCode)
            and type(pair.repeated) == "boolean" then
            metadata.precedingKey = {
                keyCode = pair.keyCode,
                ["repeat"] = pair.repeated,
            }
        end
        return metadata
    end

    function methods:trackedKeyCount()
        return pressedCount
    end

    local instance = setmetatable({}, {
        __index = methods,
        __newindex = function() error("TTY input state is read-only", 2) end,
        __metatable = false,
    })
    return instance
end

return InputState
