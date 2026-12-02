-- /lib/tty_input_policy.lua | System-reserved keyboard policy v1.1.0


local Policy = {
    version = "1.1.0",
    apiVersion = 1,
}

local DIGIT_TARGETS = {
    { name = "one", numpad = "numPad1", target = 1 },
    { name = "two", numpad = "numPad2", target = 2 },
    { name = "three", numpad = "numPad3", target = 3 },
    { name = "four", numpad = "numPad4", target = 4 },
}

local SWITCH_FUNCTION_KEYS = {
    { name = "f5", target = 1 },
    { name = "f6", target = 2 },
    { name = "f7", target = 3 },
    { name = "f8", target = 4 },
}

local function validKeyTable(keys)
    return type(keys) == "table"
end

local function code(keys, name)
    local value = keys[name]
    if type(value) == "number" and value == value
        and value ~= math.huge and value ~= -math.huge
        and value % 1 == 0 then
        return value
    end
    return nil
end

local function matchesAny(keys, keyCode, names)
    for i = 1, #names do
        local candidate = code(keys, names[i])
        if candidate ~= nil and candidate == keyCode then return true end
    end
    return false
end

local function digitTarget(keys, keyCode)
    for i = 1, #DIGIT_TARGETS do
        local item = DIGIT_TARGETS[i]
        if code(keys, item.name) == keyCode or code(keys, item.numpad) == keyCode then
            return item.target
        end
    end
    return nil
end

function Policy.resolveSwitchTarget(keys, keyCode, ctrlHeld, altHeld)
    if not validKeyTable(keys) or type(keyCode) ~= "number" then return nil end

    for i = 1, #SWITCH_FUNCTION_KEYS do
        local item = SWITCH_FUNCTION_KEYS[i]
        if code(keys, item.name) == keyCode then return item.target end
    end

    ctrlHeld = ctrlHeld == true
    altHeld = altHeld == true
    if (ctrlHeld or altHeld) and not (ctrlHeld and altHeld) then
        return digitTarget(keys, keyCode)
    end
    return nil
end

function Policy.isInterruptChord(keys, keyCode, ctrl, alt)
    if not validKeyTable(keys) or type(keyCode) ~= "number" then return false end
    local cCode = code(keys, "c")
    return ctrl == true and alt ~= true and cCode ~= nil and keyCode == cCode
end

function Policy.isTerminateChord(keys, keyCode, ctrl, alt)
    if not validKeyTable(keys) or type(keyCode) ~= "number" then return false end
    local tCode = code(keys, "t")
    return ctrl == true and alt ~= true and tCode ~= nil and keyCode == tCode
end

function Policy.isReservedChord(keys, keyCode, ctrl, alt)
    if not validKeyTable(keys) or type(keyCode) ~= "number" then
        return false
    end

    if matchesAny(keys, keyCode, { "f5", "f6", "f7", "f8" }) then
        return true, "tty.switch.function_key"
    end

    ctrl = ctrl == true
    alt = alt == true

    if (ctrl or alt) and not (ctrl and alt) then
        local target = digitTarget(keys, keyCode)
        if target ~= nil then return true, "tty.switch.numeric" end
    end

    if Policy.isInterruptChord(keys, keyCode, ctrl, alt) then
        return true, "tty.signal.interrupt"
    end

    if Policy.isTerminateChord(keys, keyCode, ctrl, alt) then
        return true, "tty.signal.terminate"
    end

    return false
end

function Policy.validateModifiers(ctrl, alt)
    if ctrl == true and alt == true then
        return false, "Ctrl+Alt bindings are unsupported because the combination may represent AltGr"
    end
    return true
end

return Policy
