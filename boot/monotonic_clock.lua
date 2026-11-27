-- NyxOS monotonic clock adapter.
-- CC:Tweaked os.clock() reports computer uptime and is suitable for measuring
-- durations. Wall-clock UTC remains reserved for human-readable timestamps.
return function(osApi)
    if type(osApi) ~= "table" or type(osApi.clock) ~= "function" then
        error("monotonic clock requires os.clock()", 2)
    end

    local function finite(value)
        return type(value) == "number" and value == value
            and value ~= math.huge and value ~= -math.huge
    end

    local ok, origin = pcall(osApi.clock)
    if not ok or not finite(origin) or origin < 0 then
        error("os.clock() returned an invalid initial sample", 2)
    end

    local lastRaw = origin
    local backwardJumps = 0
    local invalidSamples = 0

    local function sample()
        local readOk, value = pcall(osApi.clock)
        if not readOk or not finite(value) or value < 0 then
            invalidSamples = invalidSamples + 1
            return lastRaw
        end
        if value < lastRaw then
            -- Never allow elapsed-time consumers to move backwards. The
            -- regression counter keeps a broken host clock diagnosable.
            backwardJumps = backwardJumps + 1
            return lastRaw
        end
        lastRaw = value
        return lastRaw
    end

    local Clock = {}

    function Clock.now()
        return math.max(0, sample() - origin)
    end

    function Clock.elapsedMs(startSeconds)
        if not finite(startSeconds) or startSeconds < 0 then
            return nil, "elapsed-time origin must be a finite non-negative number"
        end
        return math.max(0, (Clock.now() - startSeconds) * 1000)
    end

    function Clock.diagnostics()
        return {
            source = "os.clock",
            backwardJumps = backwardJumps,
            invalidSamples = invalidSamples,
        }
    end

    return Clock
end
