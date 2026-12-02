-- NyxOS capability lookup policy.
-- NYXOS-FILE id=capability_policy kind=factory abi=2 build=nyxos-0.5.23
return function()
    local legacyAliases = {
        fs_unmount = { "mount" },
    }

    local Policy = {}

    function Policy.has(capabilities, name)
        if type(capabilities) ~= "table" or type(name) ~= "string" then return false end
        if capabilities.root == true or capabilities[name] == true then return true end
        local aliases = legacyAliases[name]
        if aliases then
            for _, alias in ipairs(aliases) do
                if capabilities[alias] == true then return true end
            end
        end
        return false
    end

    function Policy.isKnownLegacyAlias(name)
        for _, aliases in pairs(legacyAliases) do
            for _, alias in ipairs(aliases) do
                if alias == name then return true end
            end
        end
        return false
    end

    return Policy
end
