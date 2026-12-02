-- /lib/keymap.lua | Semantic keyboard binding engine v1.5.0

local Profiles = require("keymap_profiles")
local Features = require("keymap_features")
local TTYInputPolicy = require("tty_input_policy")

if type(Features) ~= "table" or Features.apiVersion ~= 1
    or type(Features.get) ~= "function" or type(Features.list) ~= "function" then
    error("Keymap feature module has an incompatible API")
end
if type(Profiles) ~= "table" or Profiles.apiVersion ~= 1
    or type(Profiles.get) ~= "function" or type(Profiles.list) ~= "function" then
    error("Keymap profile module has an incompatible API")
end
if type(TTYInputPolicy) ~= "table" or TTYInputPolicy.apiVersion ~= 1
    or type(TTYInputPolicy.isReservedChord) ~= "function"
    or type(TTYInputPolicy.validateModifiers) ~= "function" then
    error("TTY input policy has an incompatible API")
end

local Keymap = {
    version = "1.5.0",
    apiVersion = 1,
}

local MAX_CONTEXT_DEPTH = 32
local MAX_SUPPRESSED_KEY_CODES = 128

local KEY_ALIASES = {
    ["end"] = { "end", "endKey" },
    pageUp = { "pageUp", "pageup" },
    pageDown = { "pageDown", "pagedown" },
    numPadEnter = { "numPadEnter", "numpadEnter" },
}

local function validName(value, maximum)
    return type(value) == "string" and #value > 0 and #value <= (maximum or 96)
        and value:match("^[a-z][a-z0-9_.%-]*$") ~= nil
end

local function validKeyName(value)
    return type(value) == "string" and #value > 0 and #value <= 48
        and value:match("^[a-zA-Z][a-zA-Z0-9_]*$") ~= nil
end

local function isArray(value)
    if type(value) ~= "table" then return false, "must be an array" end
    local count, maximum = 0, 0
    for key in pairs(value) do
        if type(key) ~= "number" or key < 1 or key % 1 ~= 0 then
            return false, "must be a contiguous array"
        end
        count = count + 1
        if key > maximum then maximum = key end
    end
    if count ~= maximum then return false, "must be a contiguous array" end
    return true, count
end

local function copyMap(source)
    local out = {}
    if type(source) == "table" then
        for key, value in pairs(source) do out[key] = value end
    end
    return out
end

local function validateFields(source, allowed, label)
    for key in pairs(source) do
        if not allowed[key] then
            return false, label .. " contains unsupported field '" .. tostring(key) .. "'"
        end
    end
    return true
end

local BINDING_FIELDS = {
    id = true, action = true, input = true, key = true, modifiers = true,
    value = true, contexts = true, repeatPolicy = true, description = true,
    hint = true, optional = true,
}

local OPTION_FIELDS = { profile = true, contexts = true, bindings = true, overrides = true, features = true }
local OVERRIDE_FIELDS = { replaces = true, binding = true, contexts = true }

local function copyBinding(source)
    local out = {}
    for key, value in pairs(source) do
        if key == "contexts" and type(value) == "table" then
            local copied = {}
            for i = 1, #value do copied[i] = value[i] end
            out.contexts = copied
        elseif key == "modifiers" and type(value) == "table" then
            out.modifiers = copyMap(value)
        else
            out[key] = value
        end
    end
    return out
end

local function resolveKeyCode(keys, keyName)
    local names = KEY_ALIASES[keyName] or { keyName }
    for i = 1, #names do
        local ok, value = pcall(function() return keys[names[i]] end)
        if ok and type(value) == "number" and value == value
            and value ~= math.huge and value ~= -math.huge
            and value % 1 == 0 then
            return value, names[i]
        end
    end
    return nil
end

local function applyOverride(bindings, item, label)
    if type(item) ~= "table" or type(item.replaces) ~= "string"
        or type(item.binding) ~= "table" then
        return false, "Invalid " .. label .. " override"
    end
    local overrideFieldsOK, overrideFieldsErr = validateFields(item, OVERRIDE_FIELDS, label .. " override")
    if not overrideFieldsOK then return false, overrideFieldsErr end
    local bindingFieldsOK, bindingFieldsErr = validateFields(item.binding, BINDING_FIELDS, label .. " replacement")
    if not bindingFieldsOK then return false, bindingFieldsErr end
    local found = nil
    for index = 1, #bindings do
        if bindings[index].id == item.replaces then
            if found ~= nil then return false, "Ambiguous override target: " .. item.replaces end
            found = index
        end
    end
    if found == nil then return false, "Override target not found: " .. item.replaces end

    local replacement = copyBinding(item.binding)
    if item.contexts ~= nil then
        local valid, countOrErr = isArray(item.contexts)
        if not valid or countOrErr == 0 then
            return false, "Context-scoped " .. label .. " override requires a non-empty context array"
        end
        local removed = {}
        for i = 1, countOrErr do
            local context = item.contexts[i]
            if not validName(context, 48) then
                return false, "Invalid context in " .. label .. " override"
            end
            if removed[context] then
                return false, "Duplicate context in " .. label .. " override: " .. context
            end
            removed[context] = true
        end
        local original = bindings[found]
        local retained, originalContexts = {}, {}
        for i = 1, #(original.contexts or {}) do
            local context = original.contexts[i]
            originalContexts[context] = true
            if not removed[context] then retained[#retained + 1] = context end
        end
        for context in pairs(removed) do
            if not originalContexts[context] then
                return false, "Override context '" .. context .. "' is not present in " .. item.replaces
            end
        end
        local replacementContexts, replacementValid = item.binding.contexts, false
        if type(replacementContexts) == "table" then
            local replacementCount = #replacementContexts
            replacementValid = replacementCount == countOrErr
            if replacementValid then
                local replacementSet = {}
                for i = 1, replacementCount do
                    local context = replacementContexts[i]
                    if type(context) ~= "string" or not removed[context] or replacementSet[context] then
                        replacementValid = false
                        break
                    end
                    replacementSet[context] = true
                end
            end
        end
        if not replacementValid then
            return false, "Replacement binding contexts must exactly match the overridden contexts"
        end
        if #retained == 0 then
            table.remove(bindings, found)
        else
            original.contexts = retained
        end
        bindings[#bindings + 1] = replacement
    else
        table.remove(bindings, found)
        bindings[#bindings + 1] = replacement
    end
    return true
end

local function appendFeature(bindings, featureName, seenFeatures, featureNames, label)
    if not validName(featureName, 48) then
        return false, label .. " feature name must be a stable lowercase identifier"
    end
    if seenFeatures[featureName] then
        return false, "Duplicate keymap feature: " .. featureName
    end

    local definition, definitionErr = Features.get(featureName)
    if not definition then return false, definitionErr end
    if type(definition) ~= "table" then
        return false, "Invalid keymap feature: " .. featureName
    end
    local definitionFieldsOK, definitionFieldsErr = validateFields(
        definition, { bindings = true }, "Keymap feature " .. featureName)
    if not definitionFieldsOK then return false, definitionFieldsErr end

    local featureBindings = definition.bindings or {}
    local validBindings, bindingCount = isArray(featureBindings)
    if not validBindings then
        return false, "Keymap feature " .. featureName .. " bindings " .. bindingCount
    end
    for i = 1, bindingCount do
        if type(featureBindings[i]) ~= "table" then
            return false, "Invalid binding " .. tostring(i) .. " in feature " .. featureName
        end
        bindings[#bindings + 1] = copyBinding(featureBindings[i])
    end

    seenFeatures[featureName] = true
    featureNames[#featureNames + 1] = featureName
    return true
end

local function appendFeatures(bindings, featureList, seenFeatures, featureNames, label)
    if featureList == nil then return true end
    local valid, countOrErr = isArray(featureList)
    if not valid then return false, label .. " features " .. countOrErr end
    for i = 1, countOrErr do
        local ok, err = appendFeature(
            bindings, featureList[i], seenFeatures, featureNames,
            label .. " feature " .. tostring(i))
        if not ok then return false, err end
    end
    return true
end

local function cloneProfile(name, visiting, seenFeatures, featureNames)
    if type(name) ~= "string" or #name == 0 then
        return nil, "Profile name must be a non-empty string"
    end
    if visiting[name] then return nil, "Circular keymap profile inheritance: " .. name end

    local definition, definitionErr = Profiles.get(name)
    if not definition then return nil, definitionErr end
    if type(definition) ~= "table" then return nil, "Invalid keymap profile: " .. name end

    visiting[name] = true
    local bindings = {}

    if definition.extends ~= nil then
        if type(definition.extends) ~= "string" or definition.extends == name then
            visiting[name] = nil
            return nil, "Invalid parent profile for " .. name
        end
        local parentBindings, parentErr = cloneProfile(
            definition.extends, visiting, seenFeatures, featureNames)
        if not parentBindings then
            visiting[name] = nil
            return nil, parentErr
        end
        bindings = parentBindings
    end

    local overrides = definition.overrides or {}
    local validOverrides, overrideCount = isArray(overrides)
    if not validOverrides then
        visiting[name] = nil
        return nil, "Profile " .. name .. " overrides " .. overrideCount
    end

    for i = 1, overrideCount do
        local overrideOK, overrideErr = applyOverride(
            bindings, overrides[i], "profile " .. name .. " override " .. tostring(i))
        if not overrideOK then
            visiting[name] = nil
            return nil, overrideErr
        end
    end

    local featuresOK, featuresErr = appendFeatures(
        bindings, definition.features, seenFeatures, featureNames, "Profile " .. name)
    if not featuresOK then
        visiting[name] = nil
        return nil, featuresErr
    end

    local ownBindings = definition.bindings or {}
    local validBindings, bindingCount = isArray(ownBindings)
    if not validBindings then
        visiting[name] = nil
        return nil, "Profile " .. name .. " bindings " .. bindingCount
    end
    for i = 1, bindingCount do
        if type(ownBindings[i]) ~= "table" then
            visiting[name] = nil
            return nil, "Invalid binding " .. tostring(i) .. " in profile " .. name
        end
        bindings[#bindings + 1] = copyBinding(ownBindings[i])
    end

    visiting[name] = nil
    return bindings
end

local function applyOverrides(bindings, overrides, label)
    if overrides == nil then return true end
    local valid, countOrErr = isArray(overrides)
    if not valid then return false, label .. " overrides " .. countOrErr end

    for i = 1, countOrErr do
        local overrideOK, overrideErr = applyOverride(
            bindings, overrides[i], label .. " override " .. tostring(i))
        if not overrideOK then return false, overrideErr end
    end
    return true
end

local function validateContextList(contexts, bindingId)
    local valid, countOrErr = isArray(contexts)
    if not valid then return nil, "Binding " .. bindingId .. " contexts " .. countOrErr end
    if countOrErr == 0 then return nil, "Binding " .. bindingId .. " must declare at least one context" end

    local result, seen = {}, {}
    for i = 1, countOrErr do
        local context = contexts[i]
        if not validName(context, 48) then
            return nil, "Binding " .. bindingId .. " has invalid context at index " .. tostring(i)
        end
        if seen[context] then
            return nil, "Binding " .. bindingId .. " repeats context " .. context
        end
        seen[context] = true
        result[#result + 1] = context
    end
    return result
end

local function validateBinding(source, keys, seenIds)
    if type(source) ~= "table" then return nil, "Binding must be a table" end
    local fieldsOK, fieldsErr = validateFields(source, BINDING_FIELDS, "Binding")
    if not fieldsOK then return nil, fieldsErr end
    local binding = copyBinding(source)

    if not validName(binding.id, 96) then return nil, "Binding id must be a stable lowercase identifier" end
    if seenIds[binding.id] then return nil, "Duplicate binding id: " .. binding.id end
    seenIds[binding.id] = true

    if not validName(binding.action, 96) then return nil, "Binding " .. binding.id .. " has an invalid action id" end
    if binding.input ~= "key" and binding.input ~= "char" then
        return nil, "Binding " .. binding.id .. " input must be 'key' or 'char'"
    end

    local contexts, contextErr = validateContextList(binding.contexts, binding.id)
    if not contexts then return nil, contextErr end
    binding.contexts = contexts

    if binding.repeatPolicy ~= "edge" and binding.repeatPolicy ~= "repeatable" then
        return nil, "Binding " .. binding.id .. " has an invalid repeatPolicy"
    end

    if type(binding.description) ~= "string" or #binding.description == 0 or #binding.description > 128 then
        return nil, "Binding " .. binding.id .. " requires a description of 1..128 bytes"
    end
    if binding.hint ~= nil and (type(binding.hint) ~= "string" or #binding.hint > 32) then
        return nil, "Binding " .. binding.id .. " has an invalid hint"
    end

    if binding.optional ~= nil and type(binding.optional) ~= "boolean" then
        return nil, "Binding " .. binding.id .. " optional must be boolean"
    end

    if binding.input == "key" then
        if not validKeyName(binding.key) then
            return nil, "Binding " .. binding.id .. " requires a symbolic key name"
        end
        if binding.character ~= nil then return nil, "Key binding " .. binding.id .. " cannot define character" end

        local modifiers = binding.modifiers or {}
        if type(modifiers) ~= "table" then return nil, "Binding " .. binding.id .. " modifiers must be a table" end
        local ctrl = modifiers.ctrl == true
        local alt = modifiers.alt == true
        local shift = modifiers.shift == true
        if modifiers.ctrl ~= nil and type(modifiers.ctrl) ~= "boolean" then
            return nil, "Binding " .. binding.id .. " modifier ctrl must be boolean"
        end
        if modifiers.alt ~= nil and type(modifiers.alt) ~= "boolean" then
            return nil, "Binding " .. binding.id .. " modifier alt must be boolean"
        end
        if modifiers.shift ~= nil and type(modifiers.shift) ~= "boolean" then
            return nil, "Binding " .. binding.id .. " modifier shift must be boolean"
        end
        for key in pairs(modifiers) do
            if key ~= "ctrl" and key ~= "alt" and key ~= "shift" then
                return nil, "Binding " .. binding.id .. " uses unsupported modifier " .. tostring(key)
            end
        end
        local modifierOK, modifierErr = TTYInputPolicy.validateModifiers(ctrl, alt)
        if not modifierOK then return nil, "Binding " .. binding.id .. ": " .. modifierErr end
        binding.modifiers = { ctrl = ctrl, alt = alt, shift = shift }

        local keyCode, resolvedName = resolveKeyCode(keys, binding.key)
        if keyCode == nil then
            if binding.optional == true then return false, "Optional key unavailable: " .. binding.key end
            return nil, "Binding " .. binding.id .. " requires unavailable key '" .. binding.key .. "'"
        end
        binding.keyCode = keyCode
        binding.resolvedKey = resolvedName

        local reserved, reason = TTYInputPolicy.isReservedChord(keys, keyCode, ctrl, alt)
        if reserved then
            return nil, "Binding " .. binding.id .. " conflicts with system-reserved input " .. tostring(reason)
        end
    else
        if binding.key ~= nil or binding.modifiers ~= nil then
            return nil, "Character binding " .. binding.id .. " cannot define key or modifiers"
        end
        if type(binding.value) ~= "string" or #binding.value == 0 or #binding.value > 8
            or binding.value:find("[%c]") then
            return nil, "Character binding " .. binding.id .. " requires a printable value of 1..8 bytes"
        end
        binding.character = binding.value
    end

    if binding.value ~= nil and binding.input == "key" then
        local valueType = type(binding.value)
        if valueType ~= "string" and valueType ~= "number" and valueType ~= "boolean" then
            return nil, "Binding " .. binding.id .. " action value must be scalar"
        end
    end

    return binding
end

local function chordSignature(binding)
    if binding.input == "key" then
        return "key:" .. tostring(binding.keyCode)
            .. ":" .. (binding.modifiers.ctrl and "1" or "0")
            .. ":" .. (binding.modifiers.alt and "1" or "0")
            .. ":" .. (binding.modifiers.shift and "1" or "0")
    end
    return "char:" .. binding.character
end

local function validateCollisions(bindings)
    local occupied = {}
    for i = 1, #bindings do
        local binding = bindings[i]
        local signature = chordSignature(binding)
        for j = 1, #binding.contexts do
            local context = binding.contexts[j]
            occupied[context] = occupied[context] or {}
            local previous = occupied[context][signature]
            if previous then
                return false, "Keybinding collision in context '" .. context .. "': "
                    .. previous.id .. " and " .. binding.id
            end
            occupied[context][signature] = binding
        end
    end
    return true
end

local function normalizeInitialContexts(contexts)
    if contexts == nil then contexts = { "browse" } end
    local valid, countOrErr = isArray(contexts)
    if not valid then return nil, "Initial contexts " .. countOrErr end
    if countOrErr == 0 then return nil, "At least one initial context is required" end

    local stack, seenNames = {}, {}
    for i = 1, countOrErr do
        local entry = contexts[i]
        local name, fallthrough
        if type(entry) == "string" then
            name = entry
            fallthrough = false
        elseif type(entry) == "table" then
            local fieldsOK, fieldsErr = validateFields(
                entry, { name = true, fallthrough = true }, "Initial context")
            if not fieldsOK then return nil, fieldsErr end
            name = entry.name
            fallthrough = entry.fallthrough == true
            if entry.fallthrough ~= nil and type(entry.fallthrough) ~= "boolean" then
                return nil, "Initial context fallthrough must be boolean"
            end
        else
            return nil, "Invalid initial context at index " .. tostring(i)
        end
        if not validName(name, 48) then return nil, "Invalid initial context name at index " .. tostring(i) end
        if seenNames[name] then return nil, "Duplicate initial context: " .. name end
        seenNames[name] = true
        stack[#stack + 1] = { name = name, fallthrough = fallthrough, token = {} }
    end
    return stack
end

local KEY_HINTS = {
    escape = "Esc",
    enter = "Enter",
    tab = "Tab",
    backspace = "Backspace",
    delete = "Delete",
    pageUp = "PgUp",
    pageup = "PgUp",
    pageDown = "PgDn",
    pagedown = "PgDn",
    home = "Home",
    ["end"] = "End",
    endKey = "End",
    numPadEnter = "Num Enter",
    numpadEnter = "Num Enter",
    one = "1",
    two = "2",
    three = "3",
    four = "4",
    five = "5",
    six = "6",
    seven = "7",
    eight = "8",
    nine = "9",
    zero = "0",
    numPad1 = "Num1",
    numPad2 = "Num2",
    numPad3 = "Num3",
    numPad4 = "Num4",
    numPad5 = "Num5",
    numPad6 = "Num6",
    numPad7 = "Num7",
    numPad8 = "Num8",
    numPad9 = "Num9",
    numPad0 = "Num0",
    up = "Up",
    down = "Down",
    left = "Left",
    right = "Right",
}

local function defaultHint(binding)
    if binding.input == "char" then return binding.character end
    local parts = {}
    if binding.modifiers.ctrl then parts[#parts + 1] = "Ctrl" end
    if binding.modifiers.alt then parts[#parts + 1] = "Alt" end
    if binding.modifiers.shift then parts[#parts + 1] = "Shift" end
    local keyLabel = KEY_HINTS[binding.resolvedKey]
    if not keyLabel then
        local keyName = binding.resolvedKey or binding.key or "?"
        if keyName:match("^f%d+$") then
            keyLabel = keyName:upper()
        elseif keyName:match("^%a$") then
            keyLabel = keyName:upper()
        else
            keyLabel = keyName
        end
    end
    parts[#parts + 1] = keyLabel
    return table.concat(parts, "+")
end

local function contextContains(binding, name)
    for i = 1, #binding.contexts do
        if binding.contexts[i] == name then return true end
    end
    return false
end

local function copyAction(binding, context)
    local action = {
        id = binding.action,
        bindingId = binding.id,
        context = context,
        input = binding.input,
    }
    if binding.input == "key" and binding.value ~= nil then action.value = binding.value end
    if binding.input == "char" then action.value = binding.character end
    return action
end

function Keymap.create(keys, options)
    if type(keys) ~= "table" then return nil, "A key-code table is required" end
    if type(options) ~= "table" then return nil, "Keymap options must be a table" end
    local optionsOK, optionsErr = validateFields(options, OPTION_FIELDS, "Keymap options")
    if not optionsOK then return nil, optionsErr end
    if options.profile ~= nil and type(options.profile) ~= "string" then
        return nil, "Keymap profile must be a string"
    end

    local profileName = options.profile or "base"
    local seenFeatures, featureNames = {}, {}
    local bindings, profileErr = cloneProfile(profileName, {}, seenFeatures, featureNames)
    if not bindings then return nil, profileErr end

    local featuresOK, featuresErr = appendFeatures(
        bindings, options.features, seenFeatures, featureNames, "Application")
    if not featuresOK then return nil, featuresErr end

    local overrideOK, overrideErr = applyOverrides(bindings, options.overrides, "Application")
    if not overrideOK then return nil, overrideErr end

    if options.bindings ~= nil then
        local valid, countOrErr = isArray(options.bindings)
        if not valid then return nil, "Application bindings " .. countOrErr end
        for i = 1, countOrErr do
            if type(options.bindings[i]) ~= "table" then
                return nil, "Application binding " .. tostring(i) .. " must be a table"
            end
            bindings[#bindings + 1] = copyBinding(options.bindings[i])
        end
    end

    local seenIds = {}
    local compiled = {}
    for i = 1, #bindings do
        local binding, bindingErr = validateBinding(bindings[i], keys, seenIds)
        if binding == false then
        elseif not binding then
            return nil, bindingErr
        else
            compiled[#compiled + 1] = binding
        end
    end

    local collisionOK, collisionErr = validateCollisions(compiled)
    if not collisionOK then return nil, collisionErr end

    local stack, contextErr = normalizeInitialContexts(options.contexts)
    if not stack then return nil, contextErr end

    local contextStack = stack
    local bindingSet = compiled
    local methods = {}

    local suppressedKeyChars = {}
    local suppressedKeyCharCount = 0

    local function clearSuppressedKeyChar(keyCode)
        if suppressedKeyChars[keyCode] ~= nil then
            suppressedKeyChars[keyCode] = nil
            suppressedKeyCharCount = math.max(0, suppressedKeyCharCount - 1)
        end
    end

    local function setSuppressedKeyChar(keyCode, pending)
        local state = suppressedKeyChars[keyCode]
        if state then
            state.pending = pending == true
            return true
        end
        if suppressedKeyCharCount >= MAX_SUPPRESSED_KEY_CODES then
            return false
        end
        suppressedKeyChars[keyCode] = { pending = pending == true }
        suppressedKeyCharCount = suppressedKeyCharCount + 1
        return true
    end

    function methods:currentContext()
        return contextStack[#contextStack].name
    end

    function methods:pushContext(name, contextOptions)
        if not validName(name, 48) then return nil, "Invalid context name" end
        if #contextStack >= MAX_CONTEXT_DEPTH then
            return nil, "Keymap context stack limit reached"
        end
        if contextOptions == nil then contextOptions = {} end
        if type(contextOptions) ~= "table" then return nil, "Context options must be a table" end
        local contextFieldsOK, contextFieldsErr = validateFields(
            contextOptions, { fallthrough = true }, "Context options")
        if not contextFieldsOK then return nil, contextFieldsErr end
        local fallthrough = contextOptions.fallthrough == true
        if contextOptions.fallthrough ~= nil and type(contextOptions.fallthrough) ~= "boolean" then
            return nil, "Context fallthrough must be boolean"
        end
        local token = {}
        contextStack[#contextStack + 1] = {
            name = name,
            fallthrough = fallthrough,
            token = token,
        }
        return token
    end

    function methods:popContext(token)
        if #contextStack <= 1 then return false, "Cannot pop the base keymap context" end
        local top = contextStack[#contextStack]
        if token ~= top.token then return false, "Keymap contexts must be popped in LIFO order" end
        contextStack[#contextStack] = nil
        return true
    end

    function methods:resolve(input, resolveOptions)
        if resolveOptions ~= nil then
            if type(resolveOptions) ~= "table" then
                return "error", { code = "invalid_resolve_options", message = "Resolve options must be a table" }
            end
            for option in pairs(resolveOptions) do
                if option ~= "shiftFallback" then
                    return "error", { code = "invalid_resolve_options", message = "Unsupported resolve option '" .. tostring(option) .. "'" }
                end
            end
            if resolveOptions.shiftFallback ~= nil and type(resolveOptions.shiftFallback) ~= "boolean" then
                return "error", { code = "invalid_resolve_options", message = "shiftFallback must be boolean" }
            end
        end
        if type(input) ~= "table" then
            return "error", { code = "invalid_input", message = "Input event must be a table" }
        end
        local eventName = input.ev
        local sourceKeyCode, sourceRepeat
        if type(eventName) ~= "string" then
            return "error", { code = "invalid_event", message = "Input event requires string field 'ev'" }
        end
        if eventName ~= "key" and eventName ~= "char" then
            return "unhandled", nil
        end

        if eventName == "key" then
            if type(input.p1) ~= "number" or input.p1 ~= input.p1
                or input.p1 == math.huge or input.p1 == -math.huge or input.p1 % 1 ~= 0 then
                return "error", { code = "invalid_key", message = "Key event requires an integer key code" }
            end
            if type(input.p2) ~= "boolean" then
                return "error", { code = "invalid_repeat", message = "Key repeat flag p2 must be boolean" }
            end
            if type(input.ctrl) ~= "boolean" or type(input.alt) ~= "boolean" then
                return "error", { code = "invalid_modifier", message = "Key events require boolean ctrl and alt fields from TTY" }
            end
            if input.shift ~= nil and type(input.shift) ~= "boolean" then
                return "error", { code = "invalid_modifier", message = "Optional key shift field must be boolean when present" }
            end
            if input.p2 == false then
                clearSuppressedKeyChar(input.p1)
            end
        elseif type(input.p1) ~= "string" or #input.p1 == 0 or #input.p1 > 16 then
            return "error", { code = "invalid_character", message = "Character event requires a 1..16 byte string p1" }
        else
            for _, field in ipairs({ "ctrl", "alt", "shift", "altGrCandidate" }) do
                if input[field] ~= nil and type(input[field]) ~= "boolean" then
                    return "error", { code = "invalid_modifier", message = "Optional character modifier '" .. field .. "' must be boolean" }
                end
            end
            local precedingKey = nil
            if input.meta ~= nil then
                if type(input.meta) ~= "table" then
                    return "error", { code = "invalid_input_metadata", message = "Character metadata must be a table when present" }
                end
                if input.meta.precedingKey ~= nil then
                    precedingKey = input.meta.precedingKey
                    if type(precedingKey) ~= "table"
                        or type(precedingKey.keyCode) ~= "number"
                        or precedingKey.keyCode ~= precedingKey.keyCode
                        or precedingKey.keyCode == math.huge or precedingKey.keyCode == -math.huge
                        or precedingKey.keyCode % 1 ~= 0
                        or type(precedingKey["repeat"]) ~= "boolean" then
                        return "error", { code = "invalid_input_metadata", message = "Character precedingKey requires integer keyCode and boolean repeat" }
                    end
                end
            end

            if precedingKey then
                sourceKeyCode = precedingKey.keyCode
                sourceRepeat = precedingKey["repeat"]
            end

            if sourceKeyCode ~= nil then
                local consumed = suppressedKeyChars[sourceKeyCode]
                if consumed then
                    if consumed.pending then
                        consumed.pending = false
                        return "suppressed", { code = "paired_char_consumed" }
                    elseif sourceRepeat == true then
                        return "suppressed", { code = "key_repeat_consumed" }
                    elseif sourceRepeat == false then
                        clearSuppressedKeyChar(sourceKeyCode)
                    end
                end
            end

            if input.ctrl == true or input.alt == true or input.altGrCandidate == true then
                return "unhandled", nil
            end
        end

        local ctrl = input.ctrl == true
        local alt = input.alt == true
        local shift = input.shift == true

        for contextIndex = #contextStack, 1, -1 do
            local context = contextStack[contextIndex]
            for bindingIndex = 1, #bindingSet do
                local binding = bindingSet[bindingIndex]
                if contextContains(binding, context.name) then
                    local matched = false
                    if eventName == "key" and binding.input == "key"
                        and input.p1 == binding.keyCode
                        and ctrl == binding.modifiers.ctrl
                        and alt == binding.modifiers.alt
                        and shift == binding.modifiers.shift then
                        if binding.repeatPolicy == "repeatable" then
                            matched = true
                        elseif input.p2 == false then
                            matched = true
                        end
                    elseif eventName == "char" and binding.input == "char"
                        and input.p1 == binding.character then
                        matched = true
                    end
                    if matched then
                        if eventName == "key" then
                            if not setSuppressedKeyChar(input.p1, true) then
                                return "error", { code = "input_state_capacity", message = "Key character suppression state is full" }
                            end
                        elseif binding.repeatPolicy == "edge" then
                            if sourceRepeat == true then
                                return "suppressed", { code = "edge_character_repeat" }
                            end
                            if sourceKeyCode ~= nil and not setSuppressedKeyChar(sourceKeyCode, false) then
                                return "error", { code = "input_state_capacity", message = "Key character suppression state is full" }
                            end
                        end
                        return "matched", copyAction(binding, context.name)
                    end
                end
            end
            if not context.fallthrough then break end
        end
        if resolveOptions and resolveOptions.shiftFallback == true
            and eventName == "key" and input.shift == true then
            local fallback = {}
            for key, value in pairs(input) do fallback[key] = value end
            fallback.shift = false
            return methods:resolve(fallback)
        end
        return "unhandled", nil
    end

    function methods:getHints()
        local visibleContexts = {}
        for index = #contextStack, 1, -1 do
            visibleContexts[#visibleContexts + 1] = contextStack[index].name
            if not contextStack[index].fallthrough then break end
        end

        local hints, seenChords = {}, {}
        for contextIndex = 1, #visibleContexts do
            local contextName = visibleContexts[contextIndex]
            for bindingIndex = 1, #bindingSet do
                local binding = bindingSet[bindingIndex]
                if contextContains(binding, contextName) then
                    local identity = chordSignature(binding)
                    if not seenChords[identity] then
                        seenChords[identity] = true
                        local label = binding.hint
                        if type(label) ~= "string" or #label == 0 then
                            label = defaultHint(binding)
                        end
                        local hintValue
                        if binding.input == "key" then
                            hintValue = binding.value
                        else
                            hintValue = binding.character
                        end
                        hints[#hints + 1] = {
                            action = binding.action,
                            bindingId = binding.id,
                            context = contextName,
                            label = label,
                            description = binding.description,
                            value = hintValue,
                        }
                    end
                end
            end
        end
        return hints
    end

    function methods:getHint(actionId, options)
        if type(actionId) ~= "string" or not validName(actionId, 96) then
            return nil, "Action id must be a valid semantic name"
        end
        options = type(options) == "table" and options or {}
        local separator = options.separator
        if separator == nil then separator = "/" end
        if type(separator) ~= "string" or #separator > 8
            or separator:find("[%c]") then
            return nil, "Hint separator must be a short printable string"
        end

        local hints = methods.getHints(self)
        local labels, seen = {}, {}
        for index = 1, #hints do
            local hint = hints[index]
            if hint.action == actionId and type(hint.label) == "string"
                and hint.label ~= "" then
                local normalized = hint.label:lower()
                if not seen[normalized] then
                    seen[normalized] = true
                    labels[#labels + 1] = hint.label
                    if options.firstOnly == true then return hint.label end
                end
            end
        end
        if #labels == 0 then return nil end
        return table.concat(labels, separator)
    end

    function methods:profile()
        return profileName
    end

    function methods:features()
        local result = {}
        for i = 1, #featureNames do result[i] = featureNames[i] end
        return result
    end

    local instance = setmetatable({}, {
        __index = methods,
        __newindex = function() error("Keymap instance is read-only", 2) end,
        __metatable = false,
    })
    return instance
end

function Keymap.listProfiles()
    return Profiles.list()
end

function Keymap.listFeatures()
    return Features.list()
end

return Keymap
