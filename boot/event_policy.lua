-- /boot/event_policy.lua | Host event authorization and ownership policy.
-- NYXOS-FILE id=event_policy kind=factory abi=2 build=nyxos-0.5.23

return function(options)
    options = options or {}
    if type(options) ~= "table" or type(options.hasCapability) ~= "function" then
        error("event policy requires hasCapability", 2)
    end

    local rules = {
        char = { mode = "capability", capability = "event_input" },
        key = { mode = "capability", capability = "event_input" },
        key_up = { mode = "capability", capability = "event_input" },
        paste = { mode = "capability", capability = "event_input" },
        mouse_click = { mode = "capability", capability = "event_input" },
        mouse_up = { mode = "capability", capability = "event_input" },
        mouse_drag = { mode = "capability", capability = "event_input" },
        mouse_scroll = { mode = "capability", capability = "event_input" },
        terminate = { mode = "capability", capability = "event_input" },

        term_resize = { mode = "capability", capability = "display" },
        monitor_resize = { mode = "capability", capability = "display" },
        monitor_touch = { mode = "capability", capability = "display" },

        redstone = { mode = "capability", capability = "hw" },
        speaker_audio_empty = { mode = "capability", capability = "hw" },
        turtle_inventory = { mode = "capability", capability = "hw" },
        modem_message = { mode = "capability", capability = "net" },
        rednet_message = { mode = "capability", capability = "net" },

        timer = { mode = "owned", family = "timer", keyIndex = 2 },
        http_check = { mode = "owned", family = "http_check", keyIndex = 2 },
        http_success = { mode = "owned", family = "http_request", keyIndex = 2 },
        http_failure = { mode = "owned", family = "http_request", keyIndex = 2 },
        websocket_success = { mode = "owned", family = "websocket", keyIndex = 2 },
        websocket_failure = { mode = "owned", family = "websocket", keyIndex = 2 },
        websocket_message = { mode = "owned", family = "websocket", keyIndex = 2 },
        websocket_closed = { mode = "owned", family = "websocket", keyIndex = 2 },
        turtle_response = { mode = "owned", family = "turtle_response", keyIndex = 2 },

        peripheral = { mode = "kernel" },
        peripheral_detach = { mode = "kernel" },
        disk = { mode = "kernel" },
        disk_eject = { mode = "kernel" },
        task_complete = { mode = "kernel" },

        alarm = { mode = "blocked" },
        computer_command = { mode = "blocked" },
        file_transfer = { mode = "blocked" },
        setting_changed = { mode = "blocked" },
    }

    local Policy = {}

    function Policy.classify(eventName)
        if type(eventName) ~= "string" then return nil end
        return rules[eventName]
    end

    function Policy.canReceive(capabilities, eventName)
        local rule = Policy.classify(eventName)
        if not rule or rule.mode ~= "capability" then return false end

        if rule.capability == "event_input" then
            return type(capabilities) == "table" and capabilities.event_input == true
        end

        return options.hasCapability(capabilities, rule.capability) == true
    end

    function Policy.isKnown(eventName)
        return Policy.classify(eventName) ~= nil
    end

    return Policy
end
