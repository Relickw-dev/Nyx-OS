-- /boot/scheduler.lua | NyxOS Ready Queue Scheduler v0.3.0
-- Three indexed FIFO queues with deterministic priority aging. Queue nodes are
-- linked and removed immediately on cancellation/reprioritization, so stale
-- entries cannot accumulate under repeated priority changes.

return function(options)
    if options ~= nil and type(options) ~= "table" then
        error("scheduler options must be a table", 2)
    end
    options = options or {}

    local agingInterval = options.agingInterval == nil and 5 or tonumber(options.agingInterval)
    local maxQueued = options.maxQueued == nil and 128 or tonumber(options.maxQueued)
    if not agingInterval or agingInterval <= 0 or agingInterval ~= agingInterval
        or agingInterval == math.huge or agingInterval == -math.huge then
        error("agingInterval must be a finite positive number", 2)
    end
    if not maxQueued or maxQueued < 1 or maxQueued % 1 ~= 0
        or maxQueued ~= maxQueued or maxQueued == math.huge or maxQueued == -math.huge then
        error("maxQueued must be a finite positive integer", 2)
    end

    local PRIORITY_REALTIME = 1
    local PRIORITY_NORMAL = 2
    local PRIORITY_IDLE = 3

    local function newQueue()
        return { head = nil, tail = nil, count = 0 }
    end

    local queues = {
        [PRIORITY_REALTIME] = newQueue(),
        [PRIORITY_NORMAL] = newQueue(),
        [PRIORITY_IDLE] = newQueue(),
    }
    local activeById = {}
    local activeCount = 0
    local nextSequence = 1
    local metrics = {
        totalEnqueued = 0,
        totalDequeued = 0,
        totalCancelled = 0,
        totalReprioritized = 0,
        totalPromotions = 0,
        maxObservedWait = 0,
        lastDispatchWait = 0,
    }

    local function validPriority(priority)
        return type(priority) == "number" and priority % 1 == 0
            and priority >= PRIORITY_REALTIME and priority <= PRIORITY_IDLE
    end

    local function normalizeNow(now)
        now = tonumber(now)
        if not now or now ~= now or now == math.huge or now == -math.huge then
            error("scheduler timestamp must be finite", 3)
        end
        return now
    end

    local function effectivePriority(entry, now)
        if entry.priority == PRIORITY_REALTIME then return PRIORITY_REALTIME end
        local waited = math.max(0, now - entry.queuedAt)
        local promotions = math.floor(waited / agingInterval)
        -- REALTIME is reserved for explicitly privileged work. Aging may
        -- promote NORMAL/IDLE work, but must never grant the REALTIME class.
        return math.max(PRIORITY_NORMAL, entry.priority - promotions)
    end

    local function before(a, b)
        if a.queuedAt ~= b.queuedAt then return a.queuedAt < b.queuedAt end
        return a.sequence < b.sequence
    end

    local function unlink(entry)
        local queue = entry.queue
        if not queue then return false end
        if entry.prev then entry.prev.next = entry.next else queue.head = entry.next end
        if entry.next then entry.next.prev = entry.prev else queue.tail = entry.prev end
        queue.count = math.max(0, queue.count - 1)
        entry.prev = nil
        entry.next = nil
        entry.queue = nil
        return true
    end

    local function insert(queue, entry)
        -- Enqueue is normally O(1), because monotonic uptime means a new item
        -- belongs at the tail. Reprioritization retains queue age and therefore
        -- uses a bounded ordered insertion when moving between priority queues.
        local tail = queue.tail
        if not tail or before(tail, entry) then
            entry.prev = tail
            entry.next = nil
            if tail then tail.next = entry else queue.head = entry end
            queue.tail = entry
        else
            local cursor = tail
            while cursor and not before(cursor, entry) do
                cursor = cursor.prev
            end
            if cursor then
                entry.prev = cursor
                entry.next = cursor.next
                cursor.next.prev = entry
                cursor.next = entry
            else
                entry.prev = nil
                entry.next = queue.head
                queue.head.prev = entry
                queue.head = entry
            end
        end
        entry.queue = queue
        queue.count = queue.count + 1
    end

    local function makeEntry(id, priority, value, queuedAt, sequence)
        return {
            id = id,
            priority = priority,
            value = value,
            queuedAt = queuedAt,
            sequence = sequence,
            prev = nil,
            next = nil,
            queue = nil,
        }
    end

    local Scheduler = {}

    function Scheduler.enqueue(id, priority, value, now)
        if id == nil then return false, "Ready queue ID is required" end
        if not validPriority(priority) then return false, "Invalid ready queue priority" end
        now = normalizeNow(now)
        if activeById[id] then return false, "Item is already queued" end
        if activeCount >= maxQueued then return false, "Ready queue capacity exceeded" end

        local entry = makeEntry(id, priority, value, now, nextSequence)
        nextSequence = nextSequence + 1
        insert(queues[priority], entry)
        activeById[id] = entry
        activeCount = activeCount + 1
        metrics.totalEnqueued = metrics.totalEnqueued + 1
        return true
    end

    function Scheduler.reprioritize(id, priority)
        if not validPriority(priority) then return false, "Invalid ready queue priority" end
        local old = activeById[id]
        if not old then return false, "Item is not queued" end
        if old.priority == priority then return true end

        local value, queuedAt, sequence = old.value, old.queuedAt, old.sequence
        unlink(old)
        local replacement = makeEntry(id, priority, value, queuedAt, sequence)
        insert(queues[priority], replacement)
        activeById[id] = replacement
        metrics.totalReprioritized = metrics.totalReprioritized + 1
        return true
    end

    function Scheduler.cancel(id)
        local entry = activeById[id]
        if not entry then return false end
        unlink(entry)
        activeById[id] = nil
        activeCount = math.max(0, activeCount - 1)
        metrics.totalCancelled = metrics.totalCancelled + 1
        return true
    end

    function Scheduler.pop(now)
        now = normalizeNow(now)
        local best
        for priority = PRIORITY_REALTIME, PRIORITY_IDLE do
            local candidate = queues[priority].head
            if candidate then
                local candidatePriority = effectivePriority(candidate, now)
                if not best then
                    best = candidate
                else
                    local bestPriority = effectivePriority(best, now)
                    if candidatePriority < bestPriority
                        or (candidatePriority == bestPriority and before(candidate, best)) then
                        best = candidate
                    end
                end
            end
        end
        if not best then return nil end

        unlink(best)
        activeById[best.id] = nil
        activeCount = math.max(0, activeCount - 1)
        metrics.totalDequeued = metrics.totalDequeued + 1

        local waited = math.max(0, now - best.queuedAt)
        local effective = effectivePriority(best, now)
        if effective < best.priority then metrics.totalPromotions = metrics.totalPromotions + 1 end
        metrics.lastDispatchWait = waited
        if waited > metrics.maxObservedWait then metrics.maxObservedWait = waited end

        return best.value, {
            id = best.id,
            priority = best.priority,
            effectivePriority = effective,
            queuedAt = best.queuedAt,
            waited = waited,
            sequence = best.sequence,
        }
    end

    function Scheduler.isQueued(id)
        return activeById[id] ~= nil
    end

    function Scheduler.info(id, now)
        now = normalizeNow(now)
        local entry = activeById[id]
        if not entry then return nil end
        return {
            id = entry.id,
            priority = entry.priority,
            effectivePriority = effectivePriority(entry, now),
            queuedAt = entry.queuedAt,
            waited = math.max(0, now - entry.queuedAt),
            sequence = entry.sequence,
        }
    end

    function Scheduler.size()
        return activeCount
    end

    function Scheduler.stats(now)
        now = normalizeNow(now)
        local byPriority = { realtime = 0, normal = 0, idle = 0 }
        local byEffectivePriority = { realtime = 0, normal = 0, idle = 0 }
        local oldestWait = 0
        for _, entry in pairs(activeById) do
            local waited = math.max(0, now - entry.queuedAt)
            if waited > oldestWait then oldestWait = waited end
            local effective = effectivePriority(entry, now)
            local effectiveKey = effective == 1 and "realtime"
                or (effective == 2 and "normal" or "idle")
            byEffectivePriority[effectiveKey] = byEffectivePriority[effectiveKey] + 1
            local baseKey = entry.priority == 1 and "realtime"
                or (entry.priority == 2 and "normal" or "idle")
            byPriority[baseKey] = byPriority[baseKey] + 1
        end
        return {
            queued = activeCount,
            capacity = maxQueued,
            agingInterval = agingInterval,
            byPriority = byPriority,
            byEffectivePriority = byEffectivePriority,
            oldestWait = oldestWait,
            lastDispatchWait = metrics.lastDispatchWait,
            maxObservedWait = metrics.maxObservedWait,
            totalEnqueued = metrics.totalEnqueued,
            totalDequeued = metrics.totalDequeued,
            totalCancelled = metrics.totalCancelled,
            totalReprioritized = metrics.totalReprioritized,
            totalPromotions = metrics.totalPromotions,
            staleEntries = 0,
        }
    end

    function Scheduler.clear()
        queues[PRIORITY_REALTIME] = newQueue()
        queues[PRIORITY_NORMAL] = newQueue()
        queues[PRIORITY_IDLE] = newQueue()
        activeById = {}
        activeCount = 0
    end

    return Scheduler
end
