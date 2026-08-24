local QueryStats = {}
QueryStats.__index = QueryStats

-- Model-generated SQL is already parameterized ("... WHERE id = ?"), so the
-- statement text is its own fingerprint. Only rawQuery can inline literals, so
-- the normalization below exists for that case -- and the result is memoized so
-- the hot path pays for it once per distinct statement, not once per query.
function QueryStats.fingerprint(sql)
    local fp = string.gsub(tostring(sql), "'[^']*'", "'?'")
    fp = string.gsub(fp, "%d+", "N")
    fp = string.gsub(fp, "%s+", " ")
    fp = string.gsub(fp, "^%s+", "")
    fp = string.gsub(fp, "%s+$", "")
    return fp
end

function QueryStats.new(config)
    local instance = setmetatable({}, QueryStats)
    config = config or {}

    instance.samples = {}          -- key -> { avg = number, max = number, n = number }
    instance.fingerprints = {}     -- raw sql -> fingerprint
    instance.fingerprintCount = 0
    instance.maxFingerprints = math.floor(tonumber(config.MaxFingerprints) or 512)
    instance.alpha = tonumber(config.CostSmoothing) or 0.25
    instance.warned = {}

    return instance
end

function QueryStats:keyFor(sql)
    local cached = self.fingerprints[sql]
    if cached then return cached end

    local fp = QueryStats.fingerprint(sql)
    -- Bounded: a rawQuery inlining unique literals must not leak memory.
    if self.fingerprintCount < self.maxFingerprints then
        self.fingerprints[sql] = fp
        self.fingerprintCount = self.fingerprintCount + 1
    end
    return fp
end

function QueryStats:record(key, duration)
    if not key or not duration then return end

    local entry = self.samples[key]
    if not entry then
        self.samples[key] = { avg = duration, max = duration, n = 1 }
        return
    end

    entry.avg = entry.avg * (1 - self.alpha) + duration * self.alpha
    if duration > entry.max then entry.max = duration end
    entry.n = entry.n + 1
end

function QueryStats:estimate(key)
    local entry = self.samples[key]
    if not entry then return nil end
    return entry.avg
end

function QueryStats:top(n)
    local list = {}
    for key, entry in pairs(self.samples) do
        table.insert(list, { key = key, avg = entry.avg, max = entry.max, samples = entry.n })
    end
    table.sort(list, function(a, b) return a.avg > b.avg end)

    local out = {}
    for i = 1, math.min(n or 10, #list) do out[i] = list[i] end
    return out
end

-- Repeating the same advice every tick is how a warning becomes noise.
function QueryStats:warnOnce(key, message, logger)
    if self.warned[key] then return false end
    self.warned[key] = true
    if logger then logger:warn(message) end
    return true
end

return QueryStats
