local Scheduler = {}
Scheduler.__index = Scheduler

function Scheduler.new(db)
    local instance = setmetatable({}, Scheduler)
    instance.db = db
    
    -- Priority Queues: 0 (Critical/Tx), 1 (Normal), 2 (Low)
    instance.queues = {
        [0] = { head = 1, tail = 0, items = {} },
        [1] = { head = 1, tail = 0, items = {} },
        [2] = { head = 1, tail = 0, items = {} }
    }
    
    instance.deferredQueue = {}
    
    instance.activeTx = nil
    instance.lockedTables = nil -- nil means "footprint undeclared" -> lock everything
    instance.running = false
    instance.scheduled = false
    instance.paused = false
    
    return instance
end

-- Transaction control is normally classified at enqueue time by the caller (see
-- transaction.lua). Only rawQuery, which has no metadata, needs a look at the
-- text -- and then only at its first few characters, never the whole statement.
local function sniffKind(sql)
    local head = string.upper(string.gsub(string.sub(sql, 1, 24), "^%s+", ""))
    if string.match(head, "^BEGIN") then return "BEGIN" end
    if string.match(head, "^COMMIT") then return "COMMIT" end
    if string.match(head, "^ROLLBACK") then return "ROLLBACK" end
    return nil
end

function Scheduler:taskKind(task)
    local kind = task.meta and task.meta.kind
    if kind then return kind end
    return sniffKind(task.sql)
end

-- A transaction opened by a raw statement has no txKey, so nothing would ever
-- match it and its own COMMIT/ROLLBACK would be deferred forever -- locking the
-- scheduler until map change. Raw control statements are therefore allowed to
-- close a raw transaction, and only a raw one.
function Scheduler:_closesAnonymousTx(task)
    if self.activeTx ~= "UNKNOWN_TX" then return false end
    if task.txKey ~= nil then return false end

    local kind = self:taskKind(task)
    return kind == "COMMIT" or kind == "ROLLBACK"
end

-- Decides whether a task has to wait for the running transaction. The lock is
-- per-table: an economy transaction on Wallet must not stall inventory reads.
function Scheduler:_mustDefer(task)
    if not self.activeTx then return false end
    if task.txKey == self.activeTx then return false end
    if self:_closesAnonymousTx(task) then return false end

    -- No declared write-set means we cannot prove any task is independent, so
    -- we keep the old conservative behaviour and defer everything.
    if not self.lockedTables then return true end

    local tables = task.meta and task.meta.tables
    if not tables then return true end -- rawQuery: footprint unknown

    -- One connection cannot hold two write contexts: a stray write would be
    -- swallowed by the open transaction and rolled back with it.
    if task.meta.isWrite and not self.db.driver.capabilities.concurrentSessions then
        return true
    end

    for name in pairs(tables) do
        if self.lockedTables[name] then return true end
    end

    return false
end

function Scheduler:enqueue(sql, bindings, priority, txKey, onSuccess, onError, meta)
    priority = priority or 1
    if priority < 0 then priority = 0 end
    if priority > 2 then priority = 2 end

    local task = {
        sql = sql,
        bindings = bindings,
        priority = priority,
        txKey = txKey,
        meta = meta,
        onSuccess = onSuccess,
        onError = onError,
        queuedAt = SysTime()
    }

    if self:_mustDefer(task) then
        table.insert(self.deferredQueue, task)
        return
    end
    
    local q = self.queues[priority]
    q.tail = q.tail + 1
    q.items[q.tail] = task
    
    self:scheduleTick()
end

function Scheduler:scheduleTick()
    if self.paused then return end
    if not self.scheduled and not self.running then
        self.scheduled = true
        if timer and timer.Simple then
            timer.Simple(0, function() self:processQueue() end)
        else
            -- Fallback if no timer (e.g. tests without mock)
            self:processQueue()
        end
    end
end

function Scheduler:mergeDeferredQueue()
    if #self.deferredQueue == 0 then return end
    
    local temp = self.deferredQueue
    self.deferredQueue = {}
    
    for _, task in ipairs(temp) do
        -- Re-enqueue with the same priority
        local q = self.queues[task.priority]
        q.tail = q.tail + 1
        q.items[q.tail] = task
    end
end

function Scheduler:dequeueTask()
    if self.paused then return nil end
    
    local now = SysTime()
    local maxWaitTime = self.db.config.MaxWaitTime or 0.200 -- 200ms
    
    -- Starvation Prevention: Check if any task in normal/low queue has waited too long
    -- We do a quick scan of the heads of lower priority queues
    if not self.activeTx then
        for p = 1, 2 do
            local q = self.queues[p]
            if q.head <= q.tail then
                local task = q.items[q.head]
                if task and not task.processed and (now - task.queuedAt) > maxWaitTime then
                    -- Promote this task and return it immediately
                    task.processed = true
                    q.items[q.head] = nil
                    q.head = q.head + 1
                    return task
                end
            end
        end
    end
    
    -- Normal Priority Dispatch
    -- If a transaction is active, only allow priority 0 (Transaction queries) to execute.
    if self.activeTx then
        local q = self.queues[0]
        while q.head <= q.tail do
            local task = q.items[q.head]
            if task and not task.processed and (task.txKey == self.activeTx or self:_closesAnonymousTx(task)) then
                task.processed = true
                q.items[q.head] = nil
                q.head = q.head + 1
                return task
            end
            -- Note: in a perfect system, priority 0 only contains the active transaction's queries.
            -- If another transaction somehow queued something here, we skip it.
            q.head = q.head + 1
        end

        -- Anything already queued that does not conflict with the transaction's
        -- locked tables may still run. Tasks are removed in place, leaving a
        -- hole the main loop skips, so FIFO order is preserved for the rest.
        for p = 1, 2 do
            local lower = self.queues[p]
            local scan = lower.head
            while scan <= lower.tail do
                local task = lower.items[scan]
                if task and not task.processed and not self:_mustDefer(task) then
                    task.processed = true
                    lower.items[scan] = nil
                    if scan == lower.head then lower.head = lower.head + 1 end
                    return task
                end
                scan = scan + 1
            end
        end

        return nil -- everything left conflicts with the transaction
    end
    
    -- No active transaction, dispatch top priority first
    for p = 0, 2 do
        local q = self.queues[p]
        while q.head <= q.tail do
            local task = q.items[q.head]
            if task and not task.processed then
                task.processed = true
                q.items[q.head] = nil
                q.head = q.head + 1
                return task
            end
            q.head = q.head + 1
        end
        -- Reset empty queues to prevent integer overflow over weeks of uptime
        if q.head > q.tail then
            q.head = 1
            q.tail = 0
            q.items = {}
        end
    end
    
    return nil
end

function Scheduler:processQueue()
    if self.running or self.paused then return end
    self.scheduled = false
    self.running = true
    
    local startTime = SysTime()
    local budget = self.db.config.MaxExecutionTimePerTick or 0.005 -- 5ms budget
    
    while true do
        local task = self:dequeueTask()
        if not task then break end
        
        -- Start profiling query execution
        local queryStartTime = SysTime()
        
        -- Intercept Transaction Keywords. Uppercasing the whole statement on
        -- every dispatch was pure waste; the kind is carried in metadata and
        -- only raw statements fall back to sniffing their first characters.
        local kind = self:taskKind(task)

        if kind == "BEGIN" then
            self.activeTx = task.txKey or "UNKNOWN_TX"
            self.lockedTables = task.meta and task.meta.tables or nil
        elseif kind == "COMMIT" or kind == "ROLLBACK" then
            self:releaseTransactionLock()
        end


        -- Statements belonging to a transaction must all run on the same
        -- connection; pooled drivers pin a slot to this session key. Without it
        -- a transaction's BEGIN, its writes and its COMMIT round-robin across
        -- the pool and isolate nothing.
        local execOpts = task.txKey and { session = task.txKey } or nil

        if kind == "COMMIT" or kind == "ROLLBACK" then
            local releasingKey = task.txKey
            local originalSuccess, originalError = task.onSuccess, task.onError

            local function release()
                if releasingKey and self.db.driver.releaseSession then
                    self.db.driver:releaseSession(releasingKey)
                end
            end

            task.onSuccess = function(...)
                release()
                if originalSuccess then originalSuccess(...) end
            end
            task.onError = function(err)
                release()
                if originalError then originalError(err) end
            end
        end

        -- Dispatch to execution layer
        self.db.driver:execute(task.sql, task.bindings, function(...)
            local duration = SysTime() - queryStartTime
            
            -- Query Profiling: Slow Query Log
            local slowThreshold = self.db.config.SlowQueryThreshold or 0.05
            if duration > slowThreshold then
                self.db.logger:warn(string.format("Slow query detected (%.2fms): %s", duration * 1000, task.sql))
            end
            
            -- Query Profiling: Event Hook
            if self.db.onQueryCompleted then
                self.db.onQueryCompleted(task.sql, task.bindings, duration, true)
            end
            
            if task.onSuccess then task.onSuccess(...) end
        end, function(err)
            local duration = SysTime() - queryStartTime
            
            if self.db.onQueryCompleted then
                self.db.onQueryCompleted(task.sql, task.bindings, duration, false)
            end
            
            if task.onError then task.onError(err) end
        end, execOpts)
        
        -- Check Time Budget
        -- Note: If the driver is strictly asynchronous (like MySQLOO without callbacks firing instantly),
        -- the `SysTime() - startTime` loop might execute very quickly. The budget mostly caps SQLite's
        -- synchronous execution blocks.
        if SysTime() - startTime >= budget then
            break
        end
    end
    
    self.running = false
    
    -- If there are still tasks left, spill over into the next tick
    local hasPending = false
    for p = 0, 2 do
        if self.queues[p].head <= self.queues[p].tail then
            hasPending = true
            break
        end
    end
    
    if hasPending then
        self:scheduleTick()
    end
end

function Scheduler:releaseTransactionLock()
    self.activeTx = nil
    self.lockedTables = nil
    self:mergeDeferredQueue()
end

function Scheduler:pause()
    self.paused = true
end

function Scheduler:resume()
    self.paused = false
    self:scheduleTick()
end

function Scheduler:failPendingTasks(err)
    for p = 0, 2 do
        local q = self.queues[p]
        for i = q.head, q.tail do
            local task = q.items[i]
            if task and not task.processed then
                task.processed = true
                if task.onError then
                    task.onError(err)
                end
            end
        end
        q.head = 1
        q.tail = 0
        q.items = {}
    end
end

return Scheduler
