local sys = ...
local passed, failed = 0, 0
local failures = {}

local function check(id, condition, detail)
    if condition then
        passed = passed + 1
    else
        failed = failed + 1
        failures[#failures + 1] = tostring(id)
            .. (detail and (": " .. tostring(detail)) or "")
    end
end

local function makeKeys()
    return {
        c = 1, e = 2, n = 3, q = 4, t = 5, one = 6,
        leftCtrl = 341, rightCtrl = 345,
        leftAlt = 342, rightAlt = 346,
        leftShift = 340, rightShift = 344,
    }
end

local function run()
    local InputState = sys.lib.require("tty_input_state")
    local keys = makeKeys()
    check("api", type(InputState) == "table"
        and InputState.apiVersion == 1
        and InputState.version == "1.0.0"
        and type(InputState.create) == "function")

    local state, createErr = InputState.create(keys)
    check("create", state ~= nil, createErr)
    if not state then return end

    local mods = state:getModifiers()
    check("initial_modifiers", mods.ctrl == false and mods.alt == false
        and mods.shift == false and mods.altGrCandidate == false)

    pair = state:beginEvent("char")
    check("unpaired_char_has_no_owner", pair == nil)

    local keyInfo = state:keyDown(keys.q, false)
    local route, routeErr = state:bindKeyRoute(keyInfo, 101, false)
    check("initial_route", route ~= nil and route.targetPid == 101
        and route.suppressed == false, routeErr)
    local pair = state:beginEvent("char")
    check("paired_char_owner", pair ~= nil and pair.targetPid == 101
        and pair.suppressed == false)
    local charMeta = state:metadataForChar(pair)
    check("paired_char_metadata", charMeta.version == 1
        and charMeta.precedingKey ~= nil
        and charMeta.precedingKey.keyCode == keys.q
        and charMeta.precedingKey["repeat"] == false)
    state:keyUp(keys.q)

    keyInfo = state:keyDown(keys.q, false)
    route = state:bindKeyRoute(keyInfo, 111, false)
    pair = state:beginEvent("char")
    check("foreground_change_keeps_owner", route.targetPid == 111
        and pair.targetPid == 111)
    state:keyUp(keys.q)

    keyInfo = state:keyDown(keys.q, false)
    state:bindKeyRoute(keyInfo, 121, false)
    check("intervening_event_breaks_pair", state:beginEvent("timer") == nil
        and state:beginEvent("char") == nil)
    state:keyUp(keys.q)

    keyInfo = state:keyDown(keys.one, false)
    route = state:bindKeyRoute(keyInfo, 131, true)
    pair = state:beginEvent("char")
    check("reserved_key_suppresses_pair", route.suppressed == true
        and route.targetPid == nil and pair.suppressed == true)
    state:keyUp(keys.one)

    keyInfo = state:keyDown(keys.n, false)
    route = state:bindKeyRoute(keyInfo, nil, false)
    pair = state:beginEvent("char")
    check("no_foreground_suppresses_pair", route.suppressed == true
        and pair.suppressed == true and pair.targetPid == nil)
    state:keyUp(keys.n)

    state:beginEvent("key")
    keyInfo = state:keyDown(keys.q, false)
    state:bindKeyRoute(keyInfo, 141, false)

    state:beginEvent("key")
    keyInfo = state:keyDown(keys.q, false)
    route = state:bindKeyRoute(keyInfo, 142, false)
    check("duplicate_down_keeps_original_owner", route.targetPid == 141
        and route.suppressed == false)
    pair = state:beginEvent("char")
    check("duplicate_down_char_keeps_owner", pair.targetPid == 141)

    state:beginEvent("key")
    state:keyDown(keys.leftShift, false)
    state:beginEvent("key")
    keyInfo = state:keyDown(keys.q, true)
    route = state:bindKeyRoute(keyInfo, 142, false)
    pair = state:beginEvent("char")
    charMeta = state:metadataForChar(pair)
    check("repeat_keeps_original_owner", route.targetPid == 141
        and route.suppressed == false)
    check("repeat_metadata_current_event", route.repeated == true
        and route.modifiers.shift == true
        and charMeta.precedingKey["repeat"] == true
        and charMeta.modifiers.shift == true)
    state:beginEvent("key_up")
    state:keyUp(keys.q)
    state:beginEvent("key_up")
    state:keyUp(keys.leftShift)

    state:beginEvent("key_up")
    state:keyUp(keys.n)

    keyInfo = state:keyDown(keys.q, true)
    route = state:bindKeyRoute(keyInfo, 151, false)
    check("orphan_repeat_suppressed", route.targetPid == nil
        and route.suppressed == true)
    state:keyUp(keys.q)

    keyInfo = state:keyDown(keys.q, false)
    state:bindKeyRoute(keyInfo, 161, false)
    state:beginEvent("key")
    keyInfo = state:keyDown(keys.q, true)
    route = state:bindKeyRoute(keyInfo, 162, true)
    pair = state:beginEvent("char")
    check("repeat_can_promote_press_to_suppressed", route.suppressed
        and pair.suppressed and pair.targetPid == nil)
    state:beginEvent("key")
    keyInfo = state:keyDown(keys.q, true)
    route = state:bindKeyRoute(keyInfo, 163, false)
    check("suppression_persists_until_release", route.suppressed
        and route.targetPid == nil)
    state:keyUp(keys.q)

    state:beginEvent("key")
    local modifierInfo = state:keyDown(keys.leftCtrl, false)
    check("ctrl_down_is_modifier", modifierInfo.kind == "modifier"
        and modifierInfo.modifiers.ctrl)
    state:beginEvent("key_up")
    local release = state:keyUp(keys.leftCtrl)
    check("ctrl_tap_menu", release.ctrlMenu == true)

    state:beginEvent("key")
    state:keyDown(keys.leftCtrl, false)
    state:beginEvent("key")
    state:keyDown(keys.rightCtrl, false)
    state:beginEvent("key_up")
    release = state:keyUp(keys.leftCtrl)
    check("dual_ctrl_first_release", release.ctrlMenu == false
        and release.modifiers.ctrl == true)
    state:beginEvent("key_up")
    release = state:keyUp(keys.rightCtrl)
    check("dual_ctrl_final_release", release.ctrlMenu == true
        and release.modifiers.ctrl == false)

    state:beginEvent("key")
    state:keyDown(keys.leftCtrl, false)
    state:beginEvent("key")
    keyInfo = state:keyDown(keys.q, false)
    route = state:bindKeyRoute(keyInfo, 171, false)
    pair = state:beginEvent("char")
    state:beginEvent("key_up")
    state:keyUp(keys.q)
    state:beginEvent("key_up")
    release = state:keyUp(keys.leftCtrl)
    check("ctrl_used_does_not_open_menu", release.ctrlMenu == false)

    state:beginEvent("key")
    state:keyDown(keys.leftCtrl, false)
    state:beginEvent("key")
    state:keyDown(keys.rightAlt, false)
    state:beginEvent("key")
    keyInfo = state:keyDown(keys.e, false)
    check("altgr_candidate_modifiers", keyInfo.modifiers.ctrl
        and keyInfo.modifiers.alt and keyInfo.modifiers.altGrCandidate)
    route = state:bindKeyRoute(keyInfo, 181, false)
    pair = state:beginEvent("char")
    charMeta = state:metadataForChar(pair)
    check("altgr_candidate_metadata", pair.targetPid == 181
        and charMeta.modifiers.altGrCandidate == true
        and charMeta.precedingKey.keyCode == keys.e)
    state:beginEvent("key_up")
    state:keyUp(keys.e)
    state:beginEvent("key_up")
    state:keyUp(keys.rightAlt)
    state:beginEvent("key_up")
    release = state:keyUp(keys.leftCtrl)
    check("altgr_chord_not_ctrl_menu", release.ctrlMenu == false)

    state:beginEvent("key")
    modifierInfo = state:keyDown(keys.leftShift, false)
    state:beginEvent("key")
    keyInfo = state:keyDown(keys.n, false)
    check("shift_held_on_key", keyInfo.modifiers.shift == true)
    route = state:bindKeyRoute(keyInfo, 191, false)
    pair = state:beginEvent("char")
    charMeta = state:metadataForChar(pair)
    check("shift_in_char_metadata", charMeta.modifiers.shift == true
        and charMeta.precedingKey.keyCode == keys.n)
    state:beginEvent("key_up")
    state:keyUp(keys.n)
    state:beginEvent("key_up")
    release = state:keyUp(keys.leftShift)
    check("shift_release", release.modifiers.shift == false)

    state:beginEvent("key")
    state:keyDown(keys.leftShift, false)
    state:beginEvent("key")
    state:keyDown(keys.rightShift, false)
    state:beginEvent("key_up")
    release = state:keyUp(keys.leftShift)
    check("dual_shift_first_release", release.modifiers.shift == true)
    state:beginEvent("key_up")
    release = state:keyUp(keys.rightShift)
    check("dual_shift_final_release", release.modifiers.shift == false)

    state:beginEvent("key")
    state:keyDown(keys.leftCtrl, false)
    keyInfo = state:keyDown(keys.q, false)
    state:bindKeyRoute(keyInfo, 201, false)
    state:notePaste()
    check("paste_clears_pending_pair", state:beginEvent("char") == nil)
    state:beginEvent("key_up")
    state:keyUp(keys.q)
    state:beginEvent("key_up")
    release = state:keyUp(keys.leftCtrl)
    check("paste_marks_ctrl_used", release.ctrlMenu == false)

    state:beginEvent("key")
    local badKey, badKeyErr = state:keyDown("q", false)
    pair = state:beginEvent("char")
    check("bad_key_code_rejected", badKey == nil and type(badKeyErr) == "string")
    check("bad_key_suppresses_adjacent_char", pair ~= nil
        and pair.suppressed == true and pair.targetPid == nil)

    state:beginEvent("key")
    local badRepeat, badRepeatErr = state:keyDown(keys.q, "repeat")
    pair = state:beginEvent("char")
    check("bad_repeat_rejected", badRepeat == nil and type(badRepeatErr) == "string")
    check("bad_repeat_suppresses_adjacent_char", pair ~= nil
        and pair.suppressed == true and pair.targetPid == nil)

    state:beginEvent("key")
    state:keyDown(keys.leftShift, false)
    pair = state:beginEvent("char")
    check("modifier_without_route_suppresses_char", pair ~= nil
        and pair.suppressed == true and pair.targetPid == nil)
    state:beginEvent("key_up")
    state:keyUp(keys.leftShift)

    local badRelease, badReleaseErr = state:keyUp("q")
    check("bad_key_up_rejected", badRelease == nil and type(badReleaseErr) == "string")
    local missingOptional, missingOptionalErr = InputState.create({ q = 4 })
    check("optional_modifier_constants", missingOptional ~= nil, missingOptionalErr)
    local duplicateModifier, duplicateModifierErr = InputState.create({
        leftCtrl = 1, rightCtrl = 1,
    })
    check("duplicate_modifier_code_rejected", duplicateModifier == nil
        and tostring(duplicateModifierErr):find("Duplicate modifier", 1, true) ~= nil,
        duplicateModifierErr)

    local bounded = assert(InputState.create(keys, { maxTrackedKeys = 1 }))
    local firstInfo = bounded:keyDown(keys.q, false)
    local firstRoute = bounded:bindKeyRoute(firstInfo, 211, false)
    local secondInfo = bounded:keyDown(keys.n, false)
    local secondRoute = bounded:bindKeyRoute(secondInfo, 212, false)
    check("bounded_route_table", firstRoute.targetPid == 211
        and secondRoute.suppressed == true and bounded:trackedKeyCount() == 1)
    bounded:beginEvent("key_up")
    bounded:keyUp(keys.q)
    local thirdInfo = bounded:keyDown(keys.n, false)
    local thirdRoute = bounded:bindKeyRoute(thirdInfo, 213, false)
    check("route_capacity_released", thirdRoute.targetPid == 213
        and thirdRoute.suppressed == false and bounded:trackedKeyCount() == 1)

    state:beginEvent("key")
    keyInfo = state:keyDown(keys.q, false)
    route = state:bindKeyRoute(keyInfo, 221, false)
    route.targetPid = 999
    route.modifiers.ctrl = true
    pair = state:beginEvent("char")
    check("route_defensive_copy", pair.targetPid == 221
        and pair.modifiers.ctrl == false)
    state:keyUp(keys.q)
end

local ok, err = xpcall(run, function(value) return tostring(value) end)
if not ok then
    failed = failed + 1
    failures[#failures + 1] = "fatal: " .. tostring(err)
end

sys.io.writeLine(string.format("TTYINPUT P%d F%d", passed, failed), failed == 0 and "5" or "e")
for i = 1, #failures do sys.io.writeLine("  " .. failures[i], "e") end
if failed > 0 then sys.proc.exit(1) end
sys.proc.exit(0)
