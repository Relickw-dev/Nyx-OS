local sys = ...
local passed, failed = 0, 0
local failures = {}

local function check(id, condition, detail)
    if condition then
        passed = passed + 1
    else
        failed = failed + 1
        failures[#failures + 1] = tostring(id) .. (detail and (": " .. tostring(detail)) or "")
    end
end

local function makeKeys()
    return {
        c = 1, e = 2, f = 3, g = 4, h = 5, k = 6, l = 7, n = 8,
        o = 9, p = 10, q = 11, r = 12, s = 13, t = 19, u = 14, w = 15,
        x = 16, y = 17, z = 18,
        one = 21, two = 22, three = 23, four = 24, five = 25,
        six = 26, seven = 27, eight = 28, nine = 29, zero = 30,
        escape = 40, enter = 41, tab = 42, backspace = 43, delete = 44,
        left = 45, right = 46, up = 47, down = 48,
        pageUp = 49, pageDown = 50, home = 51, endKey = 52,
        f1 = 60, f5 = 64, f6 = 65, f7 = 66, f8 = 67,
        numPad1 = 71, numPad2 = 72, numPad3 = 73, numPad4 = 74,
        leftShift = 80, rightShift = 81, leftCtrl = 82, rightCtrl = 83,
        leftAlt = 84, rightAlt = 85,
    }
end

local function run()
    local keymap = sys.lib.require("keymap")
    local inputPolicy = sys.lib.require("tty_input_policy")
    local keys = makeKeys()

    check("api", keymap.apiVersion == 1 and keymap.version == "1.5.0"
        and inputPolicy.apiVersion == 1)

    local realViewer, realViewerErr = keymap.create(sys.keys, {
        profile = "viewer", contexts = { "browse" },
    })
    check("real_sys_keys", realViewer ~= nil, realViewerErr)

    local profileModule = sys.lib.require("keymap_profiles")
    check("profile_catalogue_version", profileModule.version == "1.3.0" and profileModule.apiVersion == 1)
    local profileCopy = profileModule.get("base")
    profileCopy.bindings[1].action = "tampered.action"
    local profileAfterMutation, profileAfterErr = keymap.create(keys, {
        profile = "base", contexts = { "browse" },
    })
    local profileStatus, profileAction = profileAfterMutation:resolve({
        ev = "key", p1 = keys.q, p2 = false, ctrl = false, alt = false,
    })
    check("profile_defensive_copy", profileAfterMutation ~= nil and profileAfterErr == nil
        and profileStatus == "matched" and profileAction.id == "app.quit")

    local profileNames = keymap.listProfiles()
    local foundProfiles = {}
    for i = 1, #profileNames do foundProfiles[profileNames[i]] = true end
    check("profiles", foundProfiles.base and foundProfiles.navigable and foundProfiles.viewer
        and foundProfiles.list and foundProfiles.searchable_list and foundProfiles.monitor
        and foundProfiles.diagnostic and foundProfiles.editor
        and not foundProfiles.helpful and not foundProfiles.activatable and not foundProfiles.searchable)

    local featureNames = keymap.listFeatures()
    local foundFeatures = {}
    for i = 1, #featureNames do foundFeatures[featureNames[i]] = true end
    check("features", foundFeatures.helpful and foundFeatures.activatable
        and foundFeatures.searchable and foundFeatures.focusable)

    local featureModule = sys.lib.require("keymap_features")
    local featureCopy = featureModule.get("helpful")
    featureCopy.bindings[1].action = "tampered.action"
    local helpfulFeatureMap = keymap.create(keys, {
        profile = "monitor", features = { "helpful" }, contexts = { "browse" },
    })
    local helpfulFeatureStatus, helpfulFeatureAction = "error", nil
    if helpfulFeatureMap then
        helpfulFeatureStatus, helpfulFeatureAction = helpfulFeatureMap:resolve({
            ev = "key", p1 = keys.f1, p2 = false, ctrl = false, alt = false,
        })
    end
    local defensiveFeatureNames = helpfulFeatureMap and helpfulFeatureMap:features() or {}
    defensiveFeatureNames[1] = "tampered"
    check("feature_defensive_copy_and_composition", helpfulFeatureStatus == "matched"
        and helpfulFeatureAction.id == "help.open"
        and helpfulFeatureMap:features()[1] == "helpful")

    local viewer, viewerErr = keymap.create(keys, { profile = "viewer", contexts = { "browse" } })
    check("viewer.create", type(viewer) == "table", viewerErr)
    if not viewer then return end

    local status, action = viewer:resolve({
        ev = "key", p1 = keys.q, p2 = false, ctrl = false, alt = false,
    })
    check("quit.key", status == "matched" and action.id == "app.quit"
        and action.bindingId == "base.app.quit")
    status = viewer:resolve({ ev = "char", p1 = "q" })
    check("quit_char_not_shortcut", status == "unhandled")
    status = viewer:resolve({ ev = "key", p1 = keys.q, p2 = true, ctrl = false, alt = false })
    check("quit_repeat_ignored", status == "unhandled")

    status, action = viewer:resolve({ ev = "key", p1 = keys.up, p2 = false, ctrl = false, alt = false })
    check("nav.edge", status == "matched" and action.id == "nav.up")
    status = viewer:resolve({ ev = "key", p1 = keys.up, p2 = true, ctrl = false, alt = false })
    check("nav.repeat", status == "matched")
    status = viewer:resolve({ ev = "key", p1 = keys.home, p2 = true, ctrl = false, alt = false })
    check("edge.reject.repeat", status == "unhandled")
    local missingRepeatStatus, missingRepeatError = viewer:resolve({
        ev = "key", p1 = keys.home, ctrl = false, alt = false,
    })
    check("key.repeat_metadata_required", missingRepeatStatus == "error"
        and missingRepeatError.code == "invalid_repeat")
    local missingModifierStatus, missingModifierError = viewer:resolve({
        ev = "key", p1 = keys.home, p2 = false,
    })
    check("key.modifier_metadata_required", missingModifierStatus == "error"
        and missingModifierError.code == "invalid_modifier")

    status, action = viewer:resolve({ ev = "key", p1 = keys.f, p2 = false, ctrl = true, alt = false })
    check("ctrl_f", status == "matched" and action.id == "search.open")
    status = viewer:resolve({ ev = "key", p1 = keys.f, p2 = false, ctrl = true, alt = true })
    check("altgr_not_ctrl_f", status == "unhandled")
    local shiftedMap, shiftedMapErr = keymap.create(keys, {
        profile = "base", contexts = { "browse" },
        bindings = {
            {
                id = "test.shift_f",
                action = "test.shift_f",
                input = "key",
                key = "f",
                modifiers = { shift = true },
                contexts = { "browse" },
                repeatPolicy = "edge",
                description = "Shift plus F",
            },
        },
    })
    local shiftedStatus, shiftedAction = "error", nil
    if shiftedMap then
        shiftedStatus, shiftedAction = shiftedMap:resolve({
            ev = "key", p1 = keys.f, p2 = false,
            ctrl = false, alt = false, shift = true,
        })
    end
    check("shift_binding_matches", shiftedMap ~= nil and shiftedMapErr == nil
        and shiftedStatus == "matched" and shiftedAction.id == "test.shift_f",
        shiftedMapErr)
    local plainForShift = shiftedMap and shiftedMap:resolve({
        ev = "key", p1 = keys.f, p2 = false, ctrl = false, alt = false,
    })
    check("legacy_missing_shift_defaults_false", plainForShift == "unhandled")
    local invalidShiftStatus, invalidShiftError = shiftedMap:resolve({
        ev = "key", p1 = keys.f, p2 = false,
        ctrl = false, alt = false, shift = "yes",
    })
    check("invalid_shift_rejected", invalidShiftStatus == "error"
        and invalidShiftError.code == "invalid_modifier")
    local shiftedHint = false
    if shiftedMap then
        for _, hint in ipairs(shiftedMap:getHints()) do
            if hint.action == "test.shift_f" and hint.label == "Shift+F" then
                shiftedHint = true
            end
        end
    end
    check("shift_hint", shiftedHint)
    local strictShiftStatus = shiftedMap and shiftedMap:resolve({
        ev = "key", p1 = keys.f, p2 = false, ctrl = false, alt = false, shift = true,
    })
    local fallbackShiftStatus, fallbackShiftAction = "error", nil
    if shiftedMap then
        fallbackShiftStatus, fallbackShiftAction = shiftedMap:resolve({
            ev = "key", p1 = keys.f, p2 = false, ctrl = false, alt = false, shift = true,
        }, { shiftFallback = true })
    end
    check("shift_fallback_is_opt_in", strictShiftStatus == "matched"
        and fallbackShiftStatus == "matched" and fallbackShiftAction.id == "test.shift_f")
    local baseShiftFallback = viewer:resolve({
        ev = "key", p1 = keys.q, p2 = false, ctrl = false, alt = false, shift = true,
    }, { shiftFallback = true })
    check("shift_fallback_preserves_legacy_unshifted_binding", baseShiftFallback == "matched")
    local altGrCharStatus = viewer:resolve({
        ev = "char", p1 = "n", ctrl = true, alt = true, altGrCandidate = true,
    })
    check("altgr_character_does_not_trigger_shortcut", altGrCharStatus == "unhandled")
    local invalidCharModifierStatus, invalidCharModifierError = viewer:resolve({
        ev = "char", p1 = "n", altGrCandidate = "maybe",
    })
    check("invalid_character_modifier_rejected", invalidCharModifierStatus == "error"
        and invalidCharModifierError.code == "invalid_modifier")
    status = viewer:resolve({ ev = "char", p1 = "n" })
    check("search_next_inactive", status == "unhandled")
    local resultsToken, resultsErr = viewer:pushContext("search_results", { fallthrough = true })
    check("search_results.push", resultsToken ~= nil, resultsErr)
    status, action = viewer:resolve({ ev = "char", p1 = "n" })
    check("search_next", status == "matched" and action.id == "search.next")
    status, action = viewer:resolve({
        ev = "char", p1 = "n", ctrl = false, alt = false, shift = false,
        altGrCandidate = false,
        meta = { version = 1, precedingKey = { keyCode = keys.n, ["repeat"] = true } },
    })
    check("search_next_repeatable_char", status == "matched" and action.id == "search.next")
    status, action = viewer:resolve({ ev = "char", p1 = "N" })
    check("search_previous", status == "matched" and action.id == "search.previous")
    status, action = viewer:resolve({ ev = "key", p1 = keys.escape, p2 = false, ctrl = false, alt = false })
    check("search_results.escape_cancels", status == "matched" and action.id == "app.cancel")
    check("search_results.pop", viewer:popContext(resultsToken) == true)

    local detailToken = viewer:pushContext("detail")
    status, action = viewer:resolve({ ev = "key", p1 = keys.q, p2 = false, ctrl = false, alt = false })
    check("quit_in_detail", detailToken ~= nil and status == "matched" and action.id == "app.quit")
    status, action = viewer:resolve({ ev = "key", p1 = keys.escape, p2 = false, ctrl = false, alt = false })
    check("back_in_detail", status == "matched" and action.id == "nav.back")
    check("detail.pop", viewer:popContext(detailToken) == true)
    status = viewer:resolve({ ev = "paste", p1 = "q" })
    check("paste_unhandled", status == "unhandled")
    status = viewer:resolve({ ev = "char", p1 = "unknown" })
    check("unknown_char", status == "unhandled")

    local hints = viewer:getHints()
    local hasQuitHint = false
    local hasSearchHint = false
    for i = 1, #hints do
        if hints[i].action == "app.quit" and hints[i].label == "q" then hasQuitHint = true end
        if hints[i].action == "search.open" and hints[i].label == "Ctrl+F" then hasSearchHint = true end
    end
    check("hints", hasQuitHint and hasSearchHint)

    local precedenceMap, precedenceErr = keymap.create(keys, {
        profile = "viewer",
        contexts = { "browse" },
        bindings = {
            {
                id = "test.browse.search_n_shadow",
                action = "test.browse.search_n_shadow",
                input = "char",
                value = "n",
                contexts = { "browse" },
                repeatPolicy = "repeatable",
                description = "Browse context n command",
            },
        },
    })
    local precedenceOK = precedenceMap ~= nil
    local precedenceToken
    if precedenceMap then
        precedenceToken = precedenceMap:pushContext("search_results", { fallthrough = true })
        local matchingHints = 0
        local selectedAction
        for i = 1, #precedenceMap:getHints() do
            local item = precedenceMap:getHints()[i]
            if item.label == "n" then
                matchingHints = matchingHints + 1
                selectedAction = item.action
            end
        end
        precedenceOK = precedenceOK and precedenceToken ~= nil
            and matchingHints == 1 and selectedAction == "search.next"
    end
    check("hints_follow_context_precedence", precedenceOK, precedenceErr)

    local numberHintMap, numberHintErr = keymap.create(keys, {
        profile = "base",
        contexts = { "browse" },
        bindings = {
            {
                id = "test.number.default_hint",
                action = "test.number",
                input = "key",
                key = "one",
                contexts = { "browse" },
                repeatPolicy = "edge",
                description = "Numeric key without explicit hint",
            },
        },
    })
    local numberHintOK = false
    if numberHintMap then
        local numberHints = numberHintMap:getHints()
        for i = 1, #numberHints do
            local item = numberHints[i]
            if item.action == "test.number" and item.label == "1" then
                numberHintOK = true
                break
            end
        end
    end
    check("numeric_default_hint", numberHintOK, numberHintErr)

    hints[1] = { action = "tampered" }
    local hintsAgain = viewer:getHints()
    check("hints_copy", hintsAgain[1] ~= nil and hintsAgain[1].action ~= "tampered")
    local exposedStateOK = pcall(function() viewer._bindings = {} end)
    check("instance_state_private", exposedStateOK == false)
    local methodOverwriteOK = pcall(function() viewer.resolve = function() end end)
    check("instance_methods_readonly", methodOverwriteOK == false)

    local searchToken, searchErr = viewer:pushContext("search")
    check("context.push", searchToken ~= nil, searchErr)
    status, action = viewer:resolve({ ev = "key", p1 = keys.escape, p2 = false, ctrl = false, alt = false })
    check("context.cancel", status == "matched" and action.id == "app.cancel")
    status = viewer:resolve({ ev = "char", p1 = "q" })
    check("search_does_not_quit", status == "unhandled")

    local dialogToken, dialogErr = viewer:pushContext("dialog")
    check("dialog.push", dialogToken ~= nil, dialogErr)
    local popped, popErr = viewer:popContext(searchToken)
    check("context.lifo_reject", popped == false and tostring(popErr):find("LIFO", 1, true) ~= nil)
    status, action = viewer:resolve({ ev = "key", p1 = keys.enter, p2 = false, ctrl = false, alt = false })
    check("dialog.activate", status == "matched" and action.id == "nav.activate")
    check("dialog.pop", viewer:popContext(dialogToken) == true)
    check("search.pop", viewer:popContext(searchToken) == true)
    check("base_not_popped", viewer:popContext({}) == false)
    local depthMap = keymap.create(keys, { profile = "base", contexts = { "browse" } })
    local depthOK = depthMap ~= nil
    for i = 1, 31 do
        local token = depthMap and depthMap:pushContext("custom_" .. tostring(i)) or nil
        if not token then depthOK = false break end
    end
    local overflowToken, overflowErr = depthMap:pushContext("overflow")
    check("context_depth_bounded", depthOK and overflowToken == nil
        and tostring(overflowErr):find("limit", 1, true) ~= nil, overflowErr)

    local duplicateInitial, duplicateInitialErr = keymap.create(keys, {
        profile = "base", contexts = { "browse", "browse" },
    })
    check("duplicate_initial_context_rejected", duplicateInitial == nil
        and tostring(duplicateInitialErr):find("Duplicate initial context", 1, true) ~= nil,
        duplicateInitialErr)
    local unknownInitial, unknownInitialErr = keymap.create(keys, {
        profile = "base", contexts = { { name = "browse", typo = true } },
    })
    check("unknown_initial_context_field_rejected", unknownInitial == nil
        and tostring(unknownInitialErr):find("unsupported field", 1, true) ~= nil,
        unknownInitialErr)
    local optionsMap = keymap.create(keys, { profile = "base", contexts = { "browse" } })
    local invalidPushOptions, invalidPushOptionsErr = optionsMap:pushContext("custom", false)
    check("invalid_push_options_rejected", invalidPushOptions == nil
        and tostring(invalidPushOptionsErr):find("Context options must be a table", 1, true) ~= nil,
        invalidPushOptionsErr)

    local fallthrough, fallthroughErr = keymap.create(keys, {
        profile = "viewer",
        contexts = { "browse" },
    })
    check("fallthrough.create", fallthrough ~= nil, fallthroughErr)
    if fallthrough then
        local token = fallthrough:pushContext("search", { fallthrough = true })
        status, action = fallthrough:resolve({ ev = "key", p1 = keys.up, p2 = false, ctrl = false, alt = false })
        check("explicit_fallthrough", token ~= nil and status == "matched" and action.id == "nav.up")
    end

    local listMap, listErr = keymap.create(keys, { profile = "list", contexts = { "list" } })
    check("list.create", listMap ~= nil, listErr)
    if listMap then
        status, action = listMap:resolve({ ev = "key", p1 = keys.down, p2 = false, ctrl = false, alt = false })
        check("list.navigate", status == "matched" and action.id == "nav.down")
        status, action = listMap:resolve({ ev = "key", p1 = keys.tab, p2 = false, ctrl = false, alt = false })
        check("list.focus", status == "matched" and action.id == "focus.next")
        status, action = listMap:resolve({ ev = "key", p1 = keys.enter, p2 = false, ctrl = false, alt = false })
        check("list.activate", status == "matched" and action.id == "nav.activate")
        status = listMap:resolve({ ev = "key", p1 = keys.f, p2 = false, ctrl = true, alt = false })
        check("list_does_not_assume_search", status == "unhandled")
        status = listMap:resolve({ ev = "key", p1 = keys.f1, p2 = false, ctrl = false, alt = false })
        check("list_does_not_assume_help", status == "unhandled")
    end

    local helpfulMap = keymap.create(keys, {
        profile = "monitor", features = { "helpful" }, contexts = { "browse" },
    })
    local helpfulStatus, helpfulAction = "error", nil
    if helpfulMap then
        helpfulStatus, helpfulAction = helpfulMap:resolve({
            ev = "key", p1 = keys.f1, p2 = false, ctrl = false, alt = false,
        })
    end
    check("helpful_opt_in", helpfulStatus == "matched" and helpfulAction.id == "help.open")

    local searchableList = keymap.create(keys, { profile = "searchable_list", contexts = { "list" } })
    local searchableListOK = searchableList ~= nil
    if searchableList then
        local searchStatus, searchAction = searchableList:resolve({
            ev = "key", p1 = keys.f, p2 = false, ctrl = true, alt = false,
        })
        local focusStatus, focusAction = searchableList:resolve({
            ev = "key", p1 = keys.tab, p2 = false, ctrl = false, alt = false,
        })
        searchableListOK = searchStatus == "matched" and searchAction.id == "search.open"
            and focusStatus == "matched" and focusAction.id == "focus.next"
    end
    check("searchable_list_composes_search_and_focus", searchableListOK)
    if searchableList then
        local composed = searchableList:features()
        local hasSearch, hasActivation, hasFocus = false, false, false
        for i = 1, #composed do
            if composed[i] == "searchable" then hasSearch = true end
            if composed[i] == "activatable" then hasActivation = true end
            if composed[i] == "focusable" then hasFocus = true end
        end
        check("searchable_list_feature_manifest", hasSearch and hasActivation and hasFocus)
    end

    local explicitFeatures, explicitFeaturesErr = keymap.create(keys, {
        profile = "monitor", features = { "searchable" }, contexts = { "browse" },
    })
    local explicitFeaturesOK = explicitFeatures ~= nil
    if explicitFeatures then
        status, action = explicitFeatures:resolve({
            ev = "key", p1 = keys.f, p2 = false, ctrl = true, alt = false,
        })
        explicitFeaturesOK = status == "matched" and action.id == "search.open"
    end
    check("explicit_feature_composition", explicitFeaturesOK, explicitFeaturesErr)

    local featureOverride, featureOverrideErr = keymap.create(keys, {
        profile = "monitor", features = { "helpful" }, contexts = { "browse" },
        overrides = {
            {
                replaces = "helpful.open",
                binding = {
                    id = "test.helpful.remapped",
                    action = "help.open",
                    input = "key",
                    key = "h",
                    contexts = { "browse" },
                    repeatPolicy = "edge",
                    description = "Open contextual help using h",
                    hint = "h",
                },
            },
        },
    })
    local featureOverrideOK = featureOverride ~= nil
    if featureOverride then
        local oldStatus = featureOverride:resolve({
            ev = "key", p1 = keys.f1, p2 = false, ctrl = false, alt = false,
        })
        local newStatus, newAction = featureOverride:resolve({
            ev = "key", p1 = keys.h, p2 = false, ctrl = false, alt = false,
        })
        featureOverrideOK = oldStatus == "unhandled"
            and newStatus == "matched" and newAction.id == "help.open"
    end
    check("application_override_can_replace_feature", featureOverrideOK, featureOverrideErr)

    local duplicateFeature, duplicateFeatureErr = keymap.create(keys, {
        profile = "viewer", features = { "searchable" }, contexts = { "browse" },
    })
    check("duplicate_feature_rejected", duplicateFeature == nil
        and tostring(duplicateFeatureErr):find("Duplicate keymap feature", 1, true) ~= nil,
        duplicateFeatureErr)

    local unknownFeature, unknownFeatureErr = keymap.create(keys, {
        profile = "monitor", features = { "not_a_feature" }, contexts = { "browse" },
    })
    check("unknown_feature_rejected", unknownFeature == nil
        and tostring(unknownFeatureErr):find("Unknown keymap feature", 1, true) ~= nil,
        unknownFeatureErr)

    local malformedFeatures, malformedFeaturesErr = keymap.create(keys, {
        profile = "monitor", features = { [1] = "helpful", [3] = "searchable" },
        contexts = { "browse" },
    })
    check("malformed_feature_array_rejected", malformedFeatures == nil
        and tostring(malformedFeaturesErr):find("contiguous array", 1, true) ~= nil,
        malformedFeaturesErr)

    local monitor, monitorErr = keymap.create(keys, { profile = "monitor", contexts = { "browse" } })
    check("monitor.create", monitor ~= nil, monitorErr)
    if monitor then
        status, action = monitor:resolve({ ev = "key", p1 = keys.left, p2 = false, ctrl = false, alt = false })
        check("monitor.left_is_page", status == "matched" and action.id == "page.previous")
        status = monitor:resolve({ ev = "key", p1 = keys.f, p2 = false, ctrl = true, alt = false })
        check("monitor_does_not_assume_search", status == "unhandled")
        status = monitor:resolve({ ev = "key", p1 = keys.enter, p2 = false, ctrl = false, alt = false })
        check("monitor_does_not_assume_activation", status == "unhandled")
        status = monitor:resolve({ ev = "key", p1 = keys.f1, p2 = false, ctrl = false, alt = false })
        check("monitor_does_not_assume_help", status == "unhandled")
        local detailToken = monitor:pushContext("detail")
        status, action = monitor:resolve({ ev = "key", p1 = keys.left, p2 = false, ctrl = false, alt = false })
        check("monitor.detail_keeps_navigation_left", detailToken ~= nil
            and status == "matched" and action.id == "nav.left")
        check("monitor.detail_pop", monitor:popContext(detailToken) == true)
        status, action = monitor:resolve({ ev = "key", p1 = keys.one, p2 = false, ctrl = false, alt = false })
        check("monitor.page_select", status == "matched" and action.id == "page.select" and action.value == 1)
        status = monitor:resolve({ ev = "key", p1 = keys.one, p2 = true, ctrl = false, alt = false })
        check("monitor.page_repeat_ignored", status == "unhandled")
        status, action = monitor:resolve({ ev = "key", p1 = keys.r, p2 = false, ctrl = false, alt = false })
        check("monitor.refresh", status == "matched" and action.id == "view.refresh")
        local hasPageHint = false
        for i = 1, #monitor:getHints() do
            if monitor:getHints()[i].action == "page.previous" then hasPageHint = true end
        end
        check("monitor_hint", hasPageHint)
    end

    local editor, editorErr = keymap.create(keys, { profile = "editor", contexts = { "editor" } })
    check("editor.create", editor ~= nil, editorErr)
    if editor then
        status, action = editor:resolve({ ev = "key", p1 = keys.s, p2 = false, ctrl = true, alt = false })
        check("editor_save", status == "matched" and action.id == "file.save")
        status, action = editor:resolve({ ev = "key", p1 = keys.q, p2 = false, ctrl = true, alt = false })
        check("editor_quit", status == "matched" and action.id == "app.quit")
        status, action = editor:resolve({ ev = "key", p1 = keys.tab, p2 = false, ctrl = false, alt = false })
        check("editor_tab_indent", status == "matched" and action.id == "edit.insert_tab")
        status, action = editor:resolve({ ev = "key", p1 = keys.enter, p2 = false, ctrl = false, alt = false })
        check("editor_newline", status == "matched" and action.id == "edit.insert_newline")
        status = editor:resolve({ ev = "key", p1 = keys.q, p2 = false, ctrl = false, alt = false })
        check("editor_q_not_quit", status == "unhandled")
    end

    local customMap, customMapErr = keymap.create(keys, {
        profile = "viewer", contexts = { "browse" },
        bindings = {
            {
                id = "test.custom.ctrl_r",
                action = "test.custom",
                input = "key",
                key = "r",
                modifiers = { ctrl = true },
                value = false,
                contexts = { "browse" },
                repeatPolicy = "edge",
                description = "Custom false-valued command",
            },
        },
    })
    check("custom_binding.create", customMap ~= nil, customMapErr)
    if customMap then
        status, action = customMap:resolve({
            ev = "key", p1 = keys.r, p2 = false, ctrl = true, alt = false,
        })
        check("custom_binding.false_value", status == "matched" and action.value == false)
        local customHints = customMap:getHints()
        local foundCustomHint = false
        for i = 1, #customHints do
            if customHints[i].bindingId == "test.custom.ctrl_r" then
                foundCustomHint = customHints[i].label == "Ctrl+R" and customHints[i].value == false
            end
        end
        check("custom_binding.generated_hint", foundCustomHint)
    end

    local diagnostic, diagnosticErr = keymap.create(keys, { profile = "diagnostic", contexts = { "browse" } })
    check("diagnostic.create", diagnostic ~= nil, diagnosticErr)

    local noNumPad, noNumPadErr = keymap.create(keys, { profile = "base", contexts = { "browse" } })
    check("optional_key", noNumPad ~= nil, noNumPadErr)

    local collision, collisionErr = keymap.create(keys, {
        profile = "base",
        contexts = { "browse" },
        bindings = {
            {
                id = "test.duplicate_q",
                action = "test.other",
                input = "key",
                key = "q",
                contexts = { "browse" },
                repeatPolicy = "edge",
                description = "Duplicate q",
            },
        },
    })
    check("collision_rejected", collision == nil and tostring(collisionErr):find("collision", 1, true) ~= nil, collisionErr)

    local invalidOverride, invalidOverrideErr = keymap.create(keys, {
        profile = "viewer", contexts = { "browse" },
        overrides = {
            {
                replaces = "navigable.nav.left",
                contexts = { "prompt" },
                binding = {
                    id = "test.invalid_context_override",
                    action = "test.invalid",
                    input = "key",
                    key = "left",
                    contexts = { "prompt" },
                    repeatPolicy = "repeatable",
                    description = "Invalid override context",
                },
            },
        },
    })
    check("override_unknown_context_rejected", invalidOverride == nil
        and tostring(invalidOverrideErr):find("not present", 1, true) ~= nil, invalidOverrideErr)

    local unknownField, unknownFieldErr = keymap.create(keys, {
        profile = "base", contexts = { "browse" }, unexpected = true,
    })
    check("unknown_option_rejected", unknownField == nil
        and tostring(unknownFieldErr):find("unsupported field", 1, true) ~= nil, unknownFieldErr)

    local noKey, noKeyErr = keymap.create(keys, {
        profile = "base", contexts = { "browse" },
        bindings = {
            { id = "test.missing", action = "test.missing", input = "key", key = "notAKey", contexts = { "browse" }, repeatPolicy = "edge", description = "Missing key" },
        },
    })
    check("missing_key_rejected", noKey == nil and tostring(noKeyErr):find("unavailable", 1, true) ~= nil, noKeyErr)

    local charEdge, charEdgeErr = keymap.create(keys, {
        profile = "base", contexts = { "browse" },
        bindings = {
            { id = "test.edge_char", action = "test.edge_char", input = "char", value = "!", contexts = { "browse" }, repeatPolicy = "edge", description = "Edge-triggered character shortcut" },
        },
    })
    check("char_edge_supported", charEdge ~= nil, charEdgeErr)
    if charEdge then
        local source = { version = 1, precedingKey = { keyCode = keys.f, ["repeat"] = false } }
        local firstStatus, firstAction = charEdge:resolve({
            ev = "char", p1 = "!", ctrl = false, alt = false, shift = false,
            altGrCandidate = false, meta = source,
        })
        check("char_edge_initial_action", firstStatus == "matched" and firstAction.id == "test.edge_char")
        local modalToken = charEdge:pushContext("modal", { fallthrough = false })
        local repeatStatus = charEdge:resolve({
            ev = "char", p1 = "!", ctrl = false, alt = false, shift = false,
            altGrCandidate = false,
            meta = { version = 1, precedingKey = { keyCode = keys.f, ["repeat"] = true } },
        })
        check("char_edge_repeat_suppressed_after_context_change", modalToken ~= nil and repeatStatus == "suppressed")
        charEdge:popContext(modalToken)
        local freshStatus = charEdge:resolve({
            ev = "char", p1 = "!", ctrl = false, alt = false, shift = false,
            altGrCandidate = false,
            meta = { version = 1, precedingKey = { keyCode = keys.f, ["repeat"] = false } },
        })
        check("char_edge_fresh_press_rearmed", freshStatus == "matched")
        local unexpectedRepeat = charEdge:resolve({
            ev = "char", p1 = "!", ctrl = false, alt = false, shift = false,
            altGrCandidate = false,
            meta = { version = 1, precedingKey = { keyCode = keys.f, ["repeat"] = true } },
        })
        check("char_edge_orphan_repeat_suppressed", unexpectedRepeat == "suppressed")
    end

    local pairedMap, pairedErr = keymap.create(keys, { profile = "base", contexts = { "browse" } })
    local pairedKeyStatus = pairedMap and pairedMap:resolve({
        ev = "key", p1 = keys.q, p2 = false, ctrl = false, alt = false, shift = false,
    })
    local pairedCharStatus = pairedMap and pairedMap:resolve({
        ev = "char", p1 = "q", ctrl = false, alt = false, shift = false,
        altGrCandidate = false,
        meta = { version = 1, precedingKey = { keyCode = keys.q, ["repeat"] = false } },
    })
    check("matched_key_consumes_paired_char", pairedKeyStatus == "matched" and pairedCharStatus == "suppressed", pairedErr)

    local malformedMetadataStatus = pairedMap and pairedMap:resolve({
        ev = "char", p1 = "q", ctrl = false, alt = false,
        meta = { version = 1, precedingKey = { keyCode = "q", ["repeat"] = false } },
    })
    check("malformed_preceding_key_metadata_rejected", malformedMetadataStatus == "error")

    local ctrlAlt, ctrlAltErr = keymap.create(keys, {
        profile = "base", contexts = { "browse" },
        bindings = {
            { id = "test.altgr", action = "test.altgr", input = "key", key = "f", modifiers = { ctrl = true, alt = true }, contexts = { "browse" }, repeatPolicy = "edge", description = "Unsupported AltGr chord" },
        },
    })
    check("altgr_binding_rejected", ctrlAlt == nil and tostring(ctrlAltErr):find("AltGr", 1, true) ~= nil, ctrlAltErr)

    local function expectReservedBinding(id, keyName, modifiers)
        local result, err = keymap.create(keys, {
            profile = "base", contexts = { "browse" },
            bindings = {
                {
                    id = id,
                    action = "test.reserved",
                    input = "key",
                    key = keyName,
                    modifiers = modifiers,
                    contexts = { "browse" },
                    repeatPolicy = "edge",
                    description = "Must be reserved",
                },
            },
        })
        return result == nil and tostring(err):find("system%-reserved") ~= nil
    end
    check("reject_reserved_f5", expectReservedBinding("test.reserved_f5", "f5"))
    check("reject_reserved_ctrl_c", expectReservedBinding("test.reserved_ctrl_c", "c", { ctrl = true }))
    check("reject_reserved_ctrl_t", expectReservedBinding("test.reserved_ctrl_t", "t", { ctrl = true }))
    check("reject_reserved_ctrl_digit", expectReservedBinding("test.reserved_ctrl_digit", "one", { ctrl = true }))
    check("reject_reserved_alt_digit", expectReservedBinding("test.reserved_alt_digit", "four", { alt = true }))

    local reservedCases = {
        { "f5", keys.f5, false, false, "tty.switch.function_key" },
        { "ctrl_c", keys.c, true, false, "tty.signal.interrupt" },
        { "ctrl_t", keys.t, true, false, "tty.signal.terminate" },
        { "ctrl_one", keys.one, true, false, "tty.switch.numeric" },
        { "alt_four", keys.four, false, true, "tty.switch.numeric" },
    }
    for i = 1, #reservedCases do
        local item = reservedCases[i]
        local reserved, reason = inputPolicy.isReservedChord(keys, item[2], item[3], item[4])
        check("reserved." .. item[1], reserved == true and reason == item[5], reason)
    end
    local altGrReserved = inputPolicy.isReservedChord(keys, keys.one, true, true)
    check("altgr_digit_not_tty_switch", altGrReserved == false)
    check("switch_f5", inputPolicy.resolveSwitchTarget(keys, keys.f5, false, false) == 1)
    check("switch_f8", inputPolicy.resolveSwitchTarget(keys, keys.f8, true, true) == 4)
    check("switch_ctrl_numpad", inputPolicy.resolveSwitchTarget(keys, keys.numPad3, true, false) == 3)
    check("switch_alt_digit", inputPolicy.resolveSwitchTarget(keys, keys.two, false, true) == 2)
    check("switch_altgr_digit", inputPolicy.resolveSwitchTarget(keys, keys.two, true, true) == nil)
    check("interrupt_chord", inputPolicy.isInterruptChord(keys, keys.c, true, false) == true)
    check("altgr_not_interrupt", inputPolicy.isInterruptChord(keys, keys.c, true, true) == false)
    check("terminate_chord", inputPolicy.isTerminateChord(keys, keys.t, true, false) == true)
    check("altgr_not_terminate", inputPolicy.isTerminateChord(keys, keys.t, true, true) == false)

    local expectedFunctionKeys = {
        { keys.f5, 1 }, { keys.f6, 2 }, { keys.f7, 3 }, { keys.f8, 4 },
    }
    for i = 1, #expectedFunctionKeys do
        local item = expectedFunctionKeys[i]
        for _, modifiers in ipairs({ { false, false }, { true, false }, { false, true }, { true, true } }) do
            check("switch_function_matrix_" .. tostring(i),
                inputPolicy.resolveSwitchTarget(keys, item[1], modifiers[1], modifiers[2]) == item[2])
        end
    end
    local expectedDigitKeys = {
        { keys.one, keys.numPad1, 1 }, { keys.two, keys.numPad2, 2 },
        { keys.three, keys.numPad3, 3 }, { keys.four, keys.numPad4, 4 },
    }
    for i = 1, #expectedDigitKeys do
        local item = expectedDigitKeys[i]
        for keyIndex = 1, 2 do
            check("switch_digit_ctrl_" .. tostring(i) .. "_" .. tostring(keyIndex),
                inputPolicy.resolveSwitchTarget(keys, item[keyIndex], true, false) == item[3])
            check("switch_digit_alt_" .. tostring(i) .. "_" .. tostring(keyIndex),
                inputPolicy.resolveSwitchTarget(keys, item[keyIndex], false, true) == item[3])
            check("switch_digit_altgr_" .. tostring(i) .. "_" .. tostring(keyIndex),
                inputPolicy.resolveSwitchTarget(keys, item[keyIndex], true, true) == nil)
            check("switch_digit_plain_" .. tostring(i) .. "_" .. tostring(keyIndex),
                inputPolicy.resolveSwitchTarget(keys, item[keyIndex], false, false) == nil)
        end
    end

    local quitHint = viewer:getHint("app.quit")
    check("get_hint_active_action", type(quitHint) == "string" and quitHint ~= "")
    check("get_hint_missing_action", viewer:getHint("missing.action") == nil)
    local badHint, badHintErr = viewer:getHint("INVALID ACTION")
    check("get_hint_rejects_invalid_action", badHint == nil and type(badHintErr) == "string")
    local customSeparator = viewer:getHint("app.quit", { separator = " or " })
    check("get_hint_custom_separator", type(customSeparator) == "string" and customSeparator ~= "")
    local canonicalHint = viewer:getHint("app.quit", { firstOnly = true })
    check("get_hint_first_only", type(canonicalHint) == "string" and canonicalHint ~= "")

    local badEventStatus = viewer:resolve({ ev = "key", p1 = "q", p2 = false, ctrl = false, alt = false })
    check("malformed_key_error", badEventStatus == "error")
    local badRepeatStatus = viewer:resolve({ ev = "key", p1 = keys.up, p2 = "repeat", ctrl = false, alt = false })
    check("malformed_repeat_error", badRepeatStatus == "error")
end

local ok, err = xpcall(run, function(value) return tostring(value) end)
if not ok then
    failed = failed + 1
    failures[#failures + 1] = "fatal: " .. tostring(err)
end

sys.io.writeLine(string.format("KEYMAP P%d F%d", passed, failed), failed == 0 and "5" or "e")
for i = 1, #failures do sys.io.writeLine("  " .. failures[i], "e") end
if failed > 0 then sys.proc.exit(1) end
sys.proc.exit(0)
