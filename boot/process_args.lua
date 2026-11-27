-- /boot/process_args.lua | Validated process argument snapshots.
-- Process args carry data only. Explicit I/O/resource delegation uses spawn options.
return function(options)
    options = options or {}
    if type(options) ~= "table" then error("process argument options must be a table", 2) end

    local copyPayload = options.copyPayload
    if type(copyPayload) ~= "function" then
        error("process argument copier is required", 2)
    end

    local maxArgs = options.maxArgs or 128
    if type(maxArgs) ~= "number" or maxArgs < 1 or maxArgs % 1 ~= 0 then
        error("maxArgs must be a positive integer", 2)
    end

    local Manager = {}

    function Manager.copy(args)
        if args == nil then return {} end
        if type(args) ~= "table" then return nil, "Process args must be an array table" end
        if getmetatable(args) ~= nil then
            return nil, "Process args must not have a metatable"
        end

        local count = 0
        local maximum = 0
        local key = nil
        while true do
            key = next(args, key)
            if key == nil then break end
            if type(key) ~= "number" or key < 1 or key % 1 ~= 0 or key > maxArgs then
                return nil, "Process args must be a dense array with at most " .. tostring(maxArgs) .. " entries"
            end
            count = count + 1
            if key > maximum then maximum = key end
        end
        if count ~= maximum then
            return nil, "Process args must not contain holes"
        end

        local copied, copyErr = copyPayload(args)
        if not copied then return nil, "Invalid process args: " .. tostring(copyErr) end
        return copied
    end

    return Manager
end
