local Cache = {}
Cache.__index = Cache

function Cache.new(db)
    local instance = setmetatable({}, Cache)
    instance.db = db
    instance.store = {}   -- key -> { value = any, expiresAt = number }
    instance.index = {}   -- modelName -> { query = { [key] = true }, id = { [key] = true } }
    instance.pending = {}

    -- Insertion-order FIFO used for eviction. Keys dropped by invalidate() are
    -- left behind here as tombstones and skipped when they surface; that keeps
    -- both set() and eviction O(1) amortized.
    instance.order = { head = 1, tail = 0, keys = {} }
    instance.count = 0
    instance.maxEntries = math.floor(tonumber(db.config.CacheMaxEntries) or 5000)
    instance.generation = {} -- modelName -> integer, bumped when a write is enqueued

    return instance
end

function Cache:buildKey(modelName, keyType, identifier)
    -- keyType can be "id" or "query"
    -- Example: User:id:123 or User:query:HashOfWhereClause
    return string.format("%s:%s:%s", modelName, keyType, tostring(identifier))
end

-- Keys are "<model>:<keyType>:<identifier>". The identifier is a serialized
-- statement and may itself contain colons; the model name and key type never do.
local function splitKey(key)
    return string.match(key, "^([^:]+):([^:]+):")
end

function Cache:_bucket(modelName, keyType, create)
    local model = self.index[modelName]
    if not model then
        if not create then return nil end
        model = { query = {}, id = {} }
        self.index[modelName] = model
    end
    return model[keyType]
end

function Cache:remove(key)
    if self.store[key] == nil then return end
    self.store[key] = nil
    self.count = self.count - 1

    local modelName, keyType = splitKey(key)
    if modelName then
        local bucket = self:_bucket(modelName, keyType, false)
        if bucket then bucket[key] = nil end
    end
end

function Cache:keyCount(modelName)
    local model = self.index[modelName]
    if not model then return 0 end

    local n = 0
    for _ in pairs(model.query) do n = n + 1 end
    for _ in pairs(model.id) do n = n + 1 end
    return n
end

function Cache:size()
    return self.count
end

function Cache:generationOf(modelName)
    if not modelName then return 0 end
    return self.generation[modelName] or 0
end

function Cache:bumpGeneration(modelName)
    if not modelName then return 0 end
    local nextGeneration = self:generationOf(modelName) + 1
    self.generation[modelName] = nextGeneration
    return nextGeneration
end

function Cache:_evictIfNeeded()
    local order = self.order
    while self.count > self.maxEntries and order.head <= order.tail do
        local oldest = order.keys[order.head]
        order.keys[order.head] = nil
        order.head = order.head + 1
        if oldest and self.store[oldest] ~= nil then
            self:remove(oldest)
        end
    end

    if order.head > order.tail then
        order.head = 1
        order.tail = 0
    end
end

function Cache:invalidate(modelName, identifier)
    local model = self.index[modelName]
    if not model then return end

    -- A cached query result can depend on any row of the model, so any write
    -- flushes every query key for that model. Crucially this walks only this
    -- model's keys -- never the whole store.
    for key in pairs(model.query) do
        if self.store[key] ~= nil then self.count = self.count - 1 end
        self.store[key] = nil
        model.query[key] = nil
    end

    if identifier ~= nil then
        -- Targeted write: only the affected row leaves the row cache.
        self:remove(self:buildKey(modelName, "id", identifier))
    else
        -- Mass update/delete: we do not know which rows changed.
        for key in pairs(model.id) do
            if self.store[key] ~= nil then self.count = self.count - 1 end
            self.store[key] = nil
            model.id[key] = nil
        end
    end
end

function Cache:get(key)
    local entry = self.store[key]
    if entry and SysTime() < entry.expiresAt then
        return entry.value
    end
    if entry then
        self:remove(key)
    end
    return nil
end

function Cache:set(key, value, ttl)
    ttl = ttl or self.db.config.CacheTTL or 5 -- 5 seconds default TTL

    local modelName, keyType = splitKey(key)
    if not modelName or (keyType ~= "query" and keyType ~= "id") then
        -- Refuse keys invalidate() could never reach; a silently unreachable
        -- cache entry is worse than a cache miss.
        return false
    end

    local isNew = self.store[key] == nil

    self.store[key] = {
        value = value,
        expiresAt = SysTime() + ttl
    }
    self:_bucket(modelName, keyType, true)[key] = true

    if isNew then
        self.count = self.count + 1
        local order = self.order
        order.tail = order.tail + 1
        order.keys[order.tail] = key
        self:_evictIfNeeded()
    end

    return true
end

-- Core Orchestration: Deduplication + Caching
function Cache:dedupeAndCache(key, ttl, fallbackFunc, onSuccess, onError)
    -- 1. Check Cache
    local cachedValue = self:get(key)
    if cachedValue ~= nil then
        if onSuccess then onSuccess(cachedValue) end
        return
    end

    -- 2. Check Pending (Deduplication within the same tick)
    if self.pending[key] then
        if onSuccess then table.insert(self.pending[key].successListeners, onSuccess) end
        if onError then table.insert(self.pending[key].errorListeners, onError) end
        return
    end

    -- 3. Execute Fallback intent
    local modelName = splitKey(key)

    -- A write landing while this read is in flight bumps the model's
    -- generation. We still answer every listener with the data we got, but we
    -- refuse to write a value we know is pre-write into the cache -- otherwise
    -- the stale row outlives the invalidation by a full TTL.
    local startGeneration = self:generationOf(modelName)

    self.pending[key] = {
        successListeners = { onSuccess },
        errorListeners = { onError }
    }

    fallbackFunc(function(result)
        -- Cache the result before answering listeners
        if self:generationOf(modelName) == startGeneration then
            self:set(key, result, ttl)
        end

        local listeners = self.pending[key].successListeners
        self.pending[key] = nil
        for _, cb in ipairs(listeners) do
            if cb then cb(result) end
        end
    end, function(err)
        local listeners = self.pending[key].errorListeners
        self.pending[key] = nil
        for _, cb in ipairs(listeners) do
            if cb then cb(err) end
        end
    end)
end

return Cache
