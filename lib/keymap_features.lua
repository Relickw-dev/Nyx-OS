-- /lib/keymap_features.lua | Reusable keybinding feature bundles v1.0.0

local Features = {
    version = "1.0.0",
    apiVersion = 1,
}

local definitions = {
    helpful = {
        bindings = {
            {
                id = "helpful.open",
                action = "help.open",
                input = "key",
                key = "f1",
                contexts = { "browse", "list", "detail" },
                repeatPolicy = "edge",
                description = "Open contextual help",
                hint = "F1",
            },
        },
    },

    activatable = {
        bindings = {
            {
                id = "activatable.enter",
                action = "nav.activate",
                input = "key",
                key = "enter",
                contexts = { "browse", "list", "dialog" },
                repeatPolicy = "edge",
                description = "Activate selected item",
                hint = "Enter",
            },
            {
                id = "activatable.numpad_enter",
                action = "nav.activate",
                input = "key",
                key = "numPadEnter",
                optional = true,
                contexts = { "browse", "list", "dialog" },
                repeatPolicy = "edge",
                description = "Activate selected item",
                hint = "Num Enter",
            },
        },
    },

    searchable = {
        bindings = {
            {
                id = "searchable.open",
                action = "search.open",
                input = "key",
                key = "f",
                modifiers = { ctrl = true, alt = false },
                contexts = { "browse", "list", "detail" },
                repeatPolicy = "edge",
                description = "Open search",
                hint = "Ctrl+F",
            },
            {
                id = "searchable.next",
                action = "search.next",
                input = "char",
                value = "n",
                contexts = { "search_results" },
                repeatPolicy = "repeatable",
                description = "Go to next search result",
                hint = "n",
            },
            {
                id = "searchable.previous",
                action = "search.previous",
                input = "char",
                value = "N",
                contexts = { "search_results" },
                repeatPolicy = "repeatable",
                description = "Go to previous search result",
                hint = "N",
            },
        },
    },

    focusable = {
        bindings = {
            {
                id = "focusable.next",
                action = "focus.next",
                input = "key",
                key = "tab",
                contexts = { "list" },
                repeatPolicy = "edge",
                description = "Move focus to next region",
                hint = "Tab",
            },
        },
    },
}

local function copyValue(value)
    if type(value) ~= "table" then return value end
    local out = {}
    for key, child in pairs(value) do
        out[key] = copyValue(child)
    end
    return out
end

function Features.get(name)
    if type(name) ~= "string" then return nil, "Feature name must be a string" end
    local definition = definitions[name]
    if definition == nil then return nil, "Unknown keymap feature: " .. name end
    return copyValue(definition)
end

function Features.list()
    local names = {}
    for name in pairs(definitions) do names[#names + 1] = name end
    table.sort(names)
    return names
end

return Features
