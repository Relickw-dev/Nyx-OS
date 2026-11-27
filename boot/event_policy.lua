-- /boot/event_policy.lua | Host event authorization and ownership policy.
-- Unknown host events are denied by default. Event ownership is resolved by
-- the kernel; this module only defines which routing class each event uses.

return function(options)
    options = options or {}
    if type(options) ~= "table" or type(options.hasCapability) ~= "function" then
        error("event policy requires hasCapability", 2)
    end

    local rules = {
        -- Raw terminal input is delivered only to the TTY broker.
        char = { mode = "capability", capability = "event_input" },
        key = { mode = "capability", capability = "event_input" },
        key_up = { mode = "capability", capability = "event_input" },
        paste = { mode = "capability", capability = "event_input" },
        mouse_click = { mode = "capability", capability = "event_input" },
        mouse_up = { mode = "capability", capability = "event_input" },
        mouse_drag = { mode = "capability", capability = "event_input" },
        mouse_scroll = { mode = "capability", capability = "event_input" },
        terminate = { mode = "capability", capability = "event_input" },

        -- Display events are separately protected from raw keyboard input.
        term_resize = { mode = "capability", capability = "display" },
        monitor_resize = { mode = "capability", capability = "display" },
        monitor_touch = { mode = "capability", capability = "display" },

        -- Hardware and network event streams require their corresponding
        -- capability. Device discovery and storage lifecycle stay in-kernel.
        redstone = { mode = "capability", capability = "hw" },
        speaker_audio_empty = { mode = "capability", capability = "hw" },
        turtle_inventory = { mode = "capability", capability = "hw" },
        modem_message = { mode = "capability", capability = "net" },
        rednet_message = { mode = "capability", capability = "net" },

        -- These events are routed only through an operation owner registered
        -- by a kernel-mediated API. A matching filter alone is insufficient.
        timer = { mode = "owned", family = "timer", keyIndex = 2 },
        http_check = { mode = "owned", family = "http_check", keyIndex = 2 },
        http_success = { mode = "owned", family = "http_request", keyIndex = 2 },
        http_failure = { mode = "owned", family = "http_request", keyIndex = 2 },
        websocket_success = { mode = "owned", family = "websocket", keyIndex = 2 },
        websocket_failure = { mode = "owned", family = "websocket", keyIndex = 2 },
        websocket_message = { mode = "owned", family = "websocket", keyIndex = 2 },
        websocket_closed = { mode = "owned", family = "websocket", keyIndex = 2 },
        turtle_response = { mode = "owned", family = "turtle_response", keyIndex = 2 },

        -- The kernel consumes these to maintain its device and filesystem
        -- topology. They are never exposed as unmediated host notifications.
        peripheral = { mode = "kernel" },
        peripheral_detach = { mode = "kernel" },
        disk = { mode = "kernel" },
        disk_eject = { mode = "kernel" },
        task_complete = { mode = "kernel" },

        -- These host notifications have no NyxOS broker/API yet. Recognise
        -- them explicitly but do not expose them to processes by default.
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

        -- Raw terminal input is deliberately non-root-delegable. PID 1 and
        -- other trusted kernel processes may carry the root capability, but
        -- only the explicitly authorized TTY broker receives host keystrokes.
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
