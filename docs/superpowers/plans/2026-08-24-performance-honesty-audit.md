# SpectrumDB Performance & Honesty Audit — Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Fix the six reported defects in SpectrumDB's scheduler, cache, transaction lock and driver layer, and bring every performance claim in the docs into line with what the code actually does.

**Architecture:** Four phases, each independently shippable. Phase 1 makes the cache O(model) instead of O(store) and closes its staleness race. Phase 2 replaces the instance-global transaction lock with a per-table lock, backed by real per-connection sessions on the pooled MySQL drivers. Phase 3 attacks main-thread blocking with predictive tick budgeting, heavy-query warnings and a chunked read API. Phase 4 removes avoidable allocations from the hot path, measures the remaining overhead with a benchmark, and rewrites the three false documentation claims behind a test that stops them coming back.

**Tech Stack:** Lua 5.1/LuaJIT (Garry's Mod GLua) for `lua/spectrumdb/*.lua`; TypeScript + Bun + wasmoon for the test harness in `tests/`; hand-rolled `describe`/`it`/`assert_*` test framework defined inside `tests/spectrumdb_spec.lua`.

**Spec:** `docs/superpowers/specs/2026-08-24-performance-honesty-audit.md`

## Decisions taken before execution

Settled with the plan's owner on 2026-08-24, after the design review:

1. **A transaction that writes to an undeclared table is refused.** The statement
   fails with `SPECTRUM_VALIDATION_ERROR` and the transaction is rolled back.
   Isolation must not depend on an addon having declared its write-set
   correctly; a wrong declaration becomes a loud error instead of a silent
   read of uncommitted data. Implemented in Task 8.
2. **`TransactionTimeout` defaults to 5 s and is on.** A healthy transaction on
   SQLite lasts a few ticks, so this leaves three orders of magnitude of margin
   while still catching the addon that forgets `commit()`.
3. **The global shim and the four in-repo addons are part of this pass.**
   `lua/autorun/spectrumdb_init.lua` dispatches `SpectrumDB.transaction` on
   `type(selfOrFunc) == "function"`, which the new options-table form breaks;
   economy, adminlog, playerstats and serverlog all call that global form.
   Fixed and updated in Task 8b.
4. **Execution is inline, with a checkpoint at the end of each phase.**

Assumptions taken where the review raised a question that was not answered.
Each is cheap to reverse; none blocks the work:

- **No instrumentation on cache fencing.** Under write-heavy load on a hot model
  the generation fence can suppress most caching. That is the correct trade
  (correctness over hit rate) but it is invisible. No counter is added in this
  pass.
- **No `onTransactionRolledBack` hook.** A statement whose `onSuccess` already
  fired before a rollback leaves the addon believing it succeeded. The watchdog
  logs the incident and calls the transaction's `onError`; addons are not
  notified per-statement.
- **The 5 ms tick budget is kept as-is.** It is an unmeasured default inherited
  from the current code; the benchmark in Task 12 measures orchestration
  overhead, not this figure.
- **`findEach` is a best-effort read.** A scan spanning seconds can observe a
  mix of pre- and post-write state, and a row whose primary key changes
  mid-scan can be seen twice or not at all. Documented, not fixed.

## Global Constraints

- **Target runtime is GLua (LuaJIT / Lua 5.1 semantics).** No `//` integer division, no bitwise operators, no `os.time` in library code. `goto`/labels are fine (already used in `query_builder.lua`).
- **No new dependencies.** No new Lua modules, no new npm packages. The library must keep loading with only `include()`.
- **Every existing public call signature keeps working.** `Model:create/findUnique/findMany/update/updateMany/delete/deleteMany/upsert`, `db:transaction`, `db:rawQuery`, `db:execute` may gain optional trailing parameters only.
- **The full suite must pass after every task.** Run from the `tests/` directory: `bun run_tests.ts`. It prints `All tests passed successfully!` and exits 0. First run in a fresh checkout needs `bun install` in `tests/` once.
- **New tests go at the end of `tests/spectrumdb_spec.lua`.** The `describe`, `it`, `assert_eq`, `assert_true`, `assert_false`, `initTestDB` and `include` helpers are file-local and defined around lines 241-296; anything appended after them can use them, anything placed before them cannot.
- **Config keys and their defaults** (all read as `self.db.config.<Key>`):
  - `MaxExecutionTimePerTick` = `0.005`
  - `MaxWaitTime` = `0.200`
  - `CacheTTL` = `5`
  - `SlowQueryThreshold` = `0.05`
  - `CacheMaxEntries` = `5000` (new)
  - `TransactionTimeout` = `5.0` (new)
  - `ChunkSize` = `200` (new, `Model:findEach` default)
  - `poolSize` = `4` (existing, MySQL drivers)
- **Commit style:** Conventional Commits (`feat:`, `fix:`, `perf:`, `docs:`, `test:`), one commit per task, matching the existing history.

## File Structure

| File | Change | Responsibility after this plan |
| --- | --- | --- |
| `lua/spectrumdb/cache.lua` | Modify (Tasks 1–4) | Store, per-model key index, FIFO eviction, generation fencing, dedupe |
| `lua/spectrumdb/scheduler.lua` | Modify (Tasks 5, 6, 8, 9, 12) | Queues, task metadata, per-table lock, tick budget, transaction watchdog |
| `lua/spectrumdb/query_stats.lua` | **Create** (Task 9) | SQL fingerprinting, EWMA cost estimates, one-shot warnings |
| `lua/spectrumdb/database.lua` | Modify (Tasks 5, 14) | Instance wiring, `execute` metadata passthrough, `capabilities()` |
| `lua/spectrumdb/model.lua` | Modify (Tasks 3, 4, 5, 10, 11, 12) | Query building, cache keys, task metadata, `findEach`, `contains` warning |
| `lua/spectrumdb/transaction.lua` | Modify (Tasks 6, 8) | Declared write-sets, queueing, watchdog interaction |
| `lua/spectrumdb/driver_sqlite.lua` | Modify (Tasks 6, 7) | `capabilities`, `opts` parameter (ignored), no-op `releaseSession` |
| `lua/spectrumdb/driver_mysqloo.lua` | Modify (Tasks 6, 7) | `capabilities`, session pinning to a pool slot |
| `lua/spectrumdb/driver_tmysql4.lua` | Modify (Tasks 6, 7, 14) | `capabilities`, session pinning, verified prepare support |
| `tests/spectrumdb_spec.lua` | Modify (all tasks) | All behavioural tests, appended as new suites |
| `tests/bench.lua` | **Create** (Task 13) | Overhead benchmark body |
| `tests/run_bench.ts` | **Create** (Task 13) | Bench harness entrypoint |
| `README.md` | Modify (Task 14) | Honest per-driver claims + measured overhead |
| `wiki/Concepts-Execution-Engine.md` | Modify (Tasks 4, 14) | Honest scheduler/cache semantics |
| `wiki/Addon-Integration-Guide.md` | Modify (Task 14) | Honest shared-budget claim |
| `wiki/Client-Queries.md` | Modify (Tasks 4, 11, 14) | `cache = false`, `findEach`, `rawQuery` caveats |
| `wiki/Client-Transactions.md` | Modify (Tasks 6, 8) | Per-table lock semantics, timeout |
| `wiki/log.md` | Modify (Task 14) | New changelog entry (append; do not rewrite history) |

---

# Phase 1 — Cache (complaints c and d)

### Task 1: Per-model cache index

Replaces the whole-store prefix scan in `Cache:invalidate` with per-model,
per-key-type index sets, so a write walks only the keys of the model it wrote.

**Files:**
- Modify: `lua/spectrumdb/cache.lua:1-48` (constructor, `buildKey`, `invalidate`, `get`, `set`)
- Test: `tests/spectrumdb_spec.lua` (append a new suite at end of file)

**Interfaces:**
- Consumes: nothing from earlier tasks.
- Produces:
  - `Cache:buildKey(modelName, keyType, identifier) -> string` (unchanged behaviour, `keyType` is `"query"` or `"id"`)
  - `Cache:set(key, value, ttl) -> boolean` (returns `false` and stores nothing if the key is not `model:keyType:identifier` shaped)
  - `Cache:get(key) -> value|nil`
  - `Cache:remove(key)` (new)
  - `Cache:invalidate(modelName, identifier)` (unchanged signature)
  - `Cache:keyCount(modelName) -> number` (new, test/introspection)

- [ ] **Step 1: Write the failing test**

Append to the end of `tests/spectrumdb_spec.lua`:

```lua
--------------------------------------------------------------------------------
-- CACHE INVALIDATION INDEX
--------------------------------------------------------------------------------
describe("Cache invalidation index", function()
    it("flushes only the written model's keys", function()
        local db = initTestDB()
        local cache = db.cache

        cache:set(cache:buildKey("Alpha", "query", "SELECT 1"), { 1 })
        cache:set(cache:buildKey("Alpha", "id", 7), { 7 })
        cache:set(cache:buildKey("Beta", "query", "SELECT 2"), { 2 })

        cache:invalidate("Alpha")

        assert_true(cache:get(cache:buildKey("Alpha", "query", "SELECT 1")) == nil, "Alpha query key should be flushed")
        assert_true(cache:get(cache:buildKey("Alpha", "id", 7)) == nil, "Alpha id key should be flushed")
        assert_true(cache:get(cache:buildKey("Beta", "query", "SELECT 2")) ~= nil, "Beta key must survive")
        assert_eq(cache:keyCount("Alpha"), 0, "Alpha index must be empty after invalidate")
        assert_eq(cache:keyCount("Beta"), 1, "Beta index must be untouched")
    end)

    it("keeps sibling rows when a single row is invalidated", function()
        local db = initTestDB()
        local cache = db.cache

        cache:set(cache:buildKey("Gamma", "id", 1), { 1 })
        cache:set(cache:buildKey("Gamma", "id", 2), { 2 })

        cache:invalidate("Gamma", 1)

        assert_true(cache:get(cache:buildKey("Gamma", "id", 1)) == nil, "Row 1 should be flushed")
        assert_true(cache:get(cache:buildKey("Gamma", "id", 2)) ~= nil, "Row 2 should survive a targeted invalidate")
    end)

    it("does not walk unrelated models on invalidate", function()
        local db = initTestDB()
        local cache = db.cache

        for i = 1, 4000 do
            cache:set(cache:buildKey("Bulk", "query", i), i)
        end
        cache:set(cache:buildKey("Tiny", "query", "x"), 1)

        local started = os.clock()
        cache:invalidate("Tiny")
        local elapsed = os.clock() - started

        -- A whole-store scan here would touch 4001 keys. Indexed, it touches 1.
        -- The threshold leaves three orders of magnitude of headroom, so this
        -- fails on a regression, not on a slow machine.
        assert_true(elapsed < 0.01, "invalidate() must not scan the whole store; took " .. tostring(elapsed) .. "s")
        assert_eq(cache:keyCount("Bulk"), 4000, "Bulk keys must be untouched")
    end)
end)
```

- [ ] **Step 2: Run the test and verify it fails**

Run from `tests/`: `bun run_tests.ts`
Expected: FAIL — `attempt to call a nil value (method 'keyCount')`.

- [ ] **Step 3: Rewrite `cache.lua`'s storage layer**

Replace `lua/spectrumdb/cache.lua` lines 1 through 48 (constructor through the
end of `invalidate`) with:

```lua
local Cache = {}
Cache.__index = Cache

function Cache.new(db)
    local instance = setmetatable({}, Cache)
    instance.db = db
    instance.store = {}   -- key -> { value = any, expiresAt = number }
    instance.index = {}   -- modelName -> { query = { [key] = true }, id = { [key] = true } }
    instance.pending = {}
    return instance
end

function Cache:buildKey(modelName, keyType, identifier)
    -- keyType is "id" or "query"
    -- Example: User:id:123 or User:query:<serialized statement>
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

function Cache:invalidate(modelName, identifier)
    local model = self.index[modelName]
    if not model then return end

    -- A cached query result can depend on any row of the model, so any write
    -- flushes every query key for that model. Crucially this walks only this
    -- model's keys -- never the whole store (see the audit, complaint c).
    for key in pairs(model.query) do
        self.store[key] = nil
        model.query[key] = nil
    end

    if identifier ~= nil then
        -- Targeted write: only the affected row leaves the row cache.
        self:remove(self:buildKey(modelName, "id", identifier))
    else
        -- Mass update/delete: we do not know which rows changed.
        for key in pairs(model.id) do
            self.store[key] = nil
            model.id[key] = nil
        end
    end
end
```

Then replace the existing `Cache:get` and `Cache:set` bodies (previously at
lines 50-68) with:

```lua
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

    self.store[key] = {
        value = value,
        expiresAt = SysTime() + ttl
    }
    self:_bucket(modelName, keyType, true)[key] = true
    return true
end
```

- [ ] **Step 4: Run the tests and verify they pass**

Run from `tests/`: `bun run_tests.ts`
Expected: PASS — `All tests passed successfully!`, including every pre-existing suite.

- [ ] **Step 5: Commit**

```bash
git add lua/spectrumdb/cache.lua tests/spectrumdb_spec.lua && git commit -m "perf: index cache keys per model so invalidation stops scanning the whole store"
```

---

### Task 2: Bound the cache with FIFO eviction

An unbounded store means the invalidation walk grows for the life of the server
even after Task 1. Cap it.

**Files:**
- Modify: `lua/spectrumdb/cache.lua` (constructor, `set`, `remove`; add `_evictIfNeeded`, `size`)
- Modify: `tests/spectrumdb_spec.lua:~296` (add `initTestDBWith` helper next to `initTestDB`)
- Test: `tests/spectrumdb_spec.lua` (append a new suite at end of file)

**Interfaces:**
- Consumes: `Cache:set`, `Cache:remove`, `Cache:keyCount` from Task 1.
- Produces:
  - `Cache:size() -> number` (live entry count)
  - `Cache.maxEntries` (from `config.CacheMaxEntries`, default 5000)
  - test helper `initTestDBWith(extraConfig) -> db`

- [ ] **Step 1: Add the config-aware test helper**

In `tests/spectrumdb_spec.lua`, immediately after the existing `initTestDB`
function (around line 296), add:

```lua
local function initTestDBWith(extraConfig)
    local dbLib = include("spectrumdb/database.lua")
    dbLib.Drivers = dbLib.Drivers or {}
    dbLib.Drivers.SQLite = include("spectrumdb/driver_sqlite.lua")

    local cfg = { driver = "sqlite" }
    for k, v in pairs(extraConfig or {}) do cfg[k] = v end
    return dbLib.new(cfg)
end
```

- [ ] **Step 2: Write the failing test**

Append to the end of `tests/spectrumdb_spec.lua`:

```lua
--------------------------------------------------------------------------------
-- CACHE SIZE BOUND
--------------------------------------------------------------------------------
describe("Cache size bound", function()
    it("evicts the oldest entries once CacheMaxEntries is exceeded", function()
        local db = initTestDBWith({ CacheMaxEntries = 10 })
        local cache = db.cache

        for i = 1, 15 do
            cache:set(cache:buildKey("Bounded", "query", i), i)
        end

        assert_eq(cache:size(), 10, "Store must never exceed CacheMaxEntries")
        assert_eq(cache:keyCount("Bounded"), 10, "Index must shrink with the store, not leak")
        assert_true(cache:get(cache:buildKey("Bounded", "query", 1)) == nil, "Oldest entry should have been evicted")
        assert_true(cache:get(cache:buildKey("Bounded", "query", 15)) ~= nil, "Newest entry must still be cached")
    end)

    it("does not double-count an overwritten key", function()
        local db = initTestDBWith({ CacheMaxEntries = 10 })
        local cache = db.cache
        local key = cache:buildKey("Bounded", "query", "same")

        cache:set(key, 1)
        cache:set(key, 2)

        assert_eq(cache:size(), 1, "Rewriting a key must not grow the store")
        assert_eq(cache:get(key), 2, "Rewriting a key must replace its value")
    end)
end)
```

- [ ] **Step 3: Run the test and verify it fails**

Run from `tests/`: `bun run_tests.ts`
Expected: FAIL — `attempt to call a nil value (method 'size')`.

- [ ] **Step 4: Implement the bound**

In `lua/spectrumdb/cache.lua`, extend `Cache.new` with the eviction queue and
counter (add these lines before `return instance`):

```lua
    -- Insertion-order FIFO used for eviction. Keys removed by invalidate() are
    -- left behind here as tombstones and skipped when they surface; that keeps
    -- both set() and eviction O(1) amortized.
    instance.order = { head = 1, tail = 0, keys = {} }
    instance.count = 0
    instance.maxEntries = math.floor(tonumber(db.config.CacheMaxEntries) or 5000)
```

Add these two methods after `Cache:keyCount`:

```lua
function Cache:size()
    return self.count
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
```

In `Cache:remove`, decrement the counter — change the opening lines to:

```lua
function Cache:remove(key)
    if self.store[key] == nil then return end
    self.store[key] = nil
    self.count = self.count - 1
```

`Cache:invalidate` clears `self.store` directly rather than going through
`remove`, so it has to decrement too or the count drifts up until eviction
starts firing on an empty cache. Both of its loops become:

```lua
    for key in pairs(model.query) do
        if self.store[key] ~= nil then self.count = self.count - 1 end
        self.store[key] = nil
        model.query[key] = nil
    end
```

```lua
        for key in pairs(model.id) do
            if self.store[key] ~= nil then self.count = self.count - 1 end
            self.store[key] = nil
            model.id[key] = nil
        end
```

(The `self:remove(self:buildKey(modelName, "id", identifier))` call in the
targeted branch already decrements, and needs no change.)

In `Cache:set`, track new keys and evict. Replace the store assignment block
(everything after the `splitKey` guard) with:

```lua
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
```

- [ ] **Step 5: Run the tests and verify they pass**

Run from `tests/`: `bun run_tests.ts`
Expected: PASS. The Task 1 scaling test inserts 4000 keys, under the 5000
default, so it is unaffected.

- [ ] **Step 6: Commit**

```bash
git add lua/spectrumdb/cache.lua tests/spectrumdb_spec.lua && git commit -m "perf: bound the query cache with FIFO eviction (CacheMaxEntries)"
```

---

### Task 3: Generation fencing for in-flight reads

Closes the race where a read that started before a write completes after the
write's invalidation, and writes its pre-write value into the cache for a
further full TTL.

**Files:**
- Modify: `lua/spectrumdb/cache.lua` (constructor, `dedupeAndCache`; add `generationOf`, `bumpGeneration`)
- Modify: `lua/spectrumdb/model.lua:334`, `:555`, `:588`, `:617`, `:635` (bump before each write)
- Test: `tests/spectrumdb_spec.lua` (append a new suite at end of file)

**Interfaces:**
- Consumes: `Cache:set`, `Cache:get` from Task 1.
- Produces:
  - `Cache:generationOf(modelName) -> number` (0 when never written)
  - `Cache:bumpGeneration(modelName) -> number` (new generation)
  - `Cache:dedupeAndCache(key, ttl, fallbackFunc, onSuccess, onError)` — unchanged signature, now fenced

- [ ] **Step 1: Write the failing test**

Append to the end of `tests/spectrumdb_spec.lua`:

```lua
--------------------------------------------------------------------------------
-- CACHE STALENESS FENCE
--------------------------------------------------------------------------------
describe("Cache staleness fence", function()
    it("refuses to cache a read that raced a write on the same model", function()
        local db = initTestDB()
        local cache = db.cache
        local key = cache:buildKey("Racer", "query", "SELECT * FROM Racer")

        local finish
        local delivered = nil
        cache:dedupeAndCache(key, 5, function(cbSuccess, _)
            finish = cbSuccess
        end, function(value)
            delivered = value
        end, nil)

        -- A write lands while the read is still in flight.
        cache:bumpGeneration("Racer")
        finish({ stale = true })

        assert_true(delivered ~= nil, "The waiting listener must still receive its data")
        assert_true(cache:get(key) == nil, "A result that raced a write must not enter the cache")
    end)

    it("caches normally when no write intervenes", function()
        local db = initTestDB()
        local cache = db.cache
        local key = cache:buildKey("Calm", "query", "SELECT * FROM Calm")

        local finish
        cache:dedupeAndCache(key, 5, function(cbSuccess, _)
            finish = cbSuccess
        end, function() end, nil)
        finish({ fresh = true })

        assert_true(cache:get(key) ~= nil, "Result must be cached when no write raced it")
    end)

    it("bumps the model generation when a write is enqueued, not when it lands", function()
        sql.ClearMock()
        local db = initTestDB()
        local Fenced = db:defineModel("Fenced", {
            version = 1,
            schema = {
                id = { type = db.Types.INTEGER, primaryKey = true, autoIncrement = true },
                name = { type = db.Types.STRING }
            },
            migrations = {
                [1] = function(db_mgr)
                    db_mgr:exec("CREATE TABLE Fenced (id INTEGER PRIMARY KEY AUTOINCREMENT, name TEXT)")
                end
            }
        })
        timer.RunPending()

        local before = db.cache:generationOf("Fenced")
        Fenced:create({ data = { name = "x" } })

        assert_true(db.cache:generationOf("Fenced") > before,
            "create() must bump the generation synchronously, before the write executes")
    end)
end)
```

- [ ] **Step 2: Run the test and verify it fails**

Run from `tests/`: `bun run_tests.ts`
Expected: FAIL — `attempt to call a nil value (method 'bumpGeneration')`.

- [ ] **Step 3: Add generations to the cache**

In `lua/spectrumdb/cache.lua`, add to `Cache.new` before `return instance`:

```lua
    instance.generation = {} -- modelName -> integer, bumped when a write is enqueued
```

Add after `Cache:size()`:

```lua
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
```

Then fence `Cache:dedupeAndCache`. Replace the section from the pending check
through the `fallbackFunc` success callback with:

```lua
    -- 3. Execute Fallback intent
    local modelName = splitKey(key)

    -- A write landing while this read is in flight bumps the model's
    -- generation. We still answer every listener with the data we got, but we
    -- refuse to write a value we know is pre-write into the cache -- otherwise
    -- the stale row outlives the invalidation by a full TTL (audit, complaint d).
    local startGeneration = self:generationOf(modelName)

    self.pending[key] = {
        successListeners = { onSuccess },
        errorListeners = { onError }
    }

    fallbackFunc(function(result)
        if self:generationOf(modelName) == startGeneration then
            self:set(key, result, ttl)
        end

        local listeners = self.pending[key].successListeners
        self.pending[key] = nil
        for _, cb in ipairs(listeners) do
            if cb then cb(result) end
        end
    end, function(err)
```

(The error callback body below it is unchanged.)

- [ ] **Step 4: Bump the generation on every write path**

In `lua/spectrumdb/model.lua`, insert `self.db.cache:bumpGeneration(self.name)`
on the line immediately before each of these five `self.db:execute(...)` write
calls — `Model:create` (line ~334), `Model:update` (~555), `Model:updateMany`
(~588), `Model:delete` (~617), `Model:deleteMany` (~635). Each looks like:

```lua
    -- Fence the cache before the write is queued, so any read that is already
    -- in flight refuses to cache its pre-write result.
    self.db.cache:bumpGeneration(self.name)
    self.db:execute(sql_str, bindings, self._txKey, function()
```

`ModelInstance:save` and `ModelInstance:destroy` need no change — they delegate
to `Model:update` and `Model:delete`. `Model:upsert` delegates to
`create`/`update` likewise.

- [ ] **Step 5: Run the tests and verify they pass**

Run from `tests/`: `bun run_tests.ts`
Expected: PASS.

- [ ] **Step 6: Commit**

```bash
git add lua/spectrumdb/cache.lua lua/spectrumdb/model.lua tests/spectrumdb_spec.lua && git commit -m "fix: fence in-flight reads against concurrent writes so stale rows cannot enter the cache"
```

---

### Task 4: Per-query cache opt-out and honest cache docs

Gives callers that need read-your-write a supported way to bypass the cache,
and corrects the documented dedupe window (docs say 50 ms, code says 5 s).

**Files:**
- Modify: `lua/spectrumdb/model.lua:455` and `:525` (the cache-bypass conditions)
- Modify: `wiki/Concepts-Execution-Engine.md:26` and the surrounding caching section
- Modify: `wiki/Client-Queries.md` (document `cache = false`)
- Test: `tests/spectrumdb_spec.lua` (append a new suite at end of file)

**Interfaces:**
- Consumes: `Cache:dedupeAndCache` from Task 3.
- Produces: `args.cache = false` accepted by `Model:findUnique` and `Model:findMany`.

- [ ] **Step 1: Write the failing test**

Append to the end of `tests/spectrumdb_spec.lua`:

```lua
--------------------------------------------------------------------------------
-- PER-QUERY CACHE OPT-OUT
--------------------------------------------------------------------------------
describe("Per-query cache opt-out", function()
    local function countSelects(tableName)
        local n = 0
        for _, q in ipairs(mock_query_log) do
            if string.find(q, "SELECT", 1, true) and string.find(q, tableName, 1, true) then
                n = n + 1
            end
        end
        return n
    end

    local function defineOptOutModel(db)
        return db:defineModel("OptOut", {
            version = 1,
            schema = {
                id = { type = db.Types.INTEGER, primaryKey = true, autoIncrement = true },
                name = { type = db.Types.STRING }
            },
            migrations = {
                [1] = function(db_mgr)
                    db_mgr:exec("CREATE TABLE OptOut (id INTEGER PRIMARY KEY AUTOINCREMENT, name TEXT)")
                end
            }
        })
    end

    it("serves the second identical read from cache by default", function()
        sql.ClearMock()
        local db = initTestDBWith({ enableCache = true })
        local OptOut = defineOptOutModel(db)
        timer.RunPending()

        OptOut:findUnique({ where = { id = 1 } })
        timer.RunPending()
        local afterFirst = countSelects("OptOut")

        OptOut:findUnique({ where = { id = 1 } })
        timer.RunPending()

        assert_eq(countSelects("OptOut"), afterFirst, "The second identical read should be served from cache")
    end)

    it("always hits the database when cache = false", function()
        sql.ClearMock()
        local db = initTestDBWith({ enableCache = true })
        local OptOut = defineOptOutModel(db)
        timer.RunPending()

        OptOut:findUnique({ where = { id = 1 }, cache = false })
        timer.RunPending()
        local afterFirst = countSelects("OptOut")

        OptOut:findUnique({ where = { id = 1 }, cache = false })
        timer.RunPending()

        assert_eq(countSelects("OptOut"), afterFirst + 1, "cache = false must force a fresh query")
    end)
end)
```

- [ ] **Step 2: Run the test and verify it fails**

Run from `tests/`: `bun run_tests.ts`
Expected: FAIL — `cache = false must force a fresh query` (the second read is served from cache).

- [ ] **Step 3: Honour the flag**

In `lua/spectrumdb/model.lua`, change the bypass condition in `Model:findUnique`
(line ~455) and `Model:findMany` (line ~525) from:

```lua
    if self._txKey or not self.db.config.enableCache or args.include then
```

to:

```lua
    -- args.cache == false is an explicit read-your-write opt-out; see
    -- wiki/Client-Queries.md. Includes still bypass because join-aware
    -- invalidation is not implemented.
    if self._txKey or not self.db.config.enableCache or args.include or args.cache == false then
```

- [ ] **Step 4: Run the tests and verify they pass**

Run from `tests/`: `bun run_tests.ts`
Expected: PASS.

- [ ] **Step 5: Correct the cache documentation**

In `wiki/Concepts-Execution-Engine.md`, replace the in-flight deduplication
bullet (line 26) with:

```markdown
- **In-flight Deduplication**: If another addon requests the exact same query while the first one is still executing, SpectrumDB **does not execute a second SQL query**. It tethers the second callback to the first; when the database responds, both callbacks fire with the same data table.
- **Result Caching**: A completed read is cached for `CacheTTL` seconds (**default 5 seconds**, not 50 ms) and only when `enableCache` is set. Any write to that model flushes its cached queries.
- **Staleness window**: Between a cached read and the write that invalidates it, callers can act on data up to `CacheTTL` old. A read that is already in flight when a write lands is delivered to its caller but is *not* cached, so a stale row cannot outlive the write. If you need read-your-write on a specific query, pass `cache = false`.
- **The cache is per-process**: On a MySQL deployment with several game servers, a write on server A is invisible to server B's cache until the TTL expires. Set `CacheTTL` low, or `enableCache = false`, for data shared across servers.
```

In `wiki/Client-Queries.md`, add a section documenting the opt-out:

```markdown
### Bypassing the cache for a single query

`findUnique` and `findMany` accept `cache = false`. The query then always goes
to the database, and its result is not written to the cache. Use it when you
must observe your own write immediately.

```lua
Wallet:findUnique({ where = { steamid = id }, cache = false }, function(row)
    -- guaranteed to reflect every write that completed before this call
end)
```

Queries with `include` and queries inside a transaction already bypass the
cache; you do not need the flag for those.
```

- [ ] **Step 6: Commit**

```bash
git add lua/spectrumdb/model.lua wiki/Concepts-Execution-Engine.md wiki/Client-Queries.md tests/spectrumdb_spec.lua && git commit -m "feat: add per-query cache opt-out and correct the documented cache semantics"
```

---

# Phase 2 — Transactions (complaint b)

### Task 5: Tag every scheduled task with its table footprint

Prerequisite for the per-table lock. Also removes the full-string
`string.upper(task.sql)` that ran on every single dispatch, and the dead
`queryCompleted` local.

**Files:**
- Modify: `lua/spectrumdb/scheduler.lua:25-50` (`enqueue`), `:146-212` (`processQueue`)
- Modify: `lua/spectrumdb/database.lua:113-120` (`execute`, `rawQuery`)
- Modify: `lua/spectrumdb/model.lua` (all seven `self.db:execute` call sites)
- Modify: `lua/spectrumdb/transaction.lua:68`, `:71`, `:85`, `:93`
- Test: `tests/spectrumdb_spec.lua` (append a new suite at end of file)

**Interfaces:**
- Consumes: nothing from earlier tasks.
- Produces:
  - `Scheduler:enqueue(sql, bindings, priority, txKey, onSuccess, onError, meta)` — `meta` optional
  - `meta = { tables = { [tableName] = true } | nil, isWrite = boolean | nil, kind = "BEGIN" | "COMMIT" | "ROLLBACK" | nil }`; `tables == nil` means "footprint unknown"
  - `SpectrumDB:execute(query_str, bindings, txKey, onSuccess, onError, priority, meta)`
  - `task.meta` readable on every queued task

- [ ] **Step 1: Write the failing test**

Append to the end of `tests/spectrumdb_spec.lua`:

```lua
--------------------------------------------------------------------------------
-- TASK METADATA
--------------------------------------------------------------------------------
describe("Task metadata", function()
    it("records the table footprint and write flag of a model query", function()
        sql.ClearMock()
        local db = initTestDB()
        local Tagged = db:defineModel("Tagged", {
            version = 1,
            schema = {
                id = { type = db.Types.INTEGER, primaryKey = true, autoIncrement = true },
                name = { type = db.Types.STRING }
            },
            migrations = {
                [1] = function(db_mgr)
                    db_mgr:exec("CREATE TABLE Tagged (id INTEGER PRIMARY KEY AUTOINCREMENT, name TEXT)")
                end
            }
        })
        timer.RunPending()

        Tagged:create({ data = { name = "a" } })
        local writeTask = db.scheduler.queues[1].items[db.scheduler.queues[1].head]
        assert_true(writeTask ~= nil, "The insert should be sitting in the normal queue")
        assert_true(writeTask.meta ~= nil, "Every task must carry metadata")
        assert_true(writeTask.meta.tables["Tagged"] == true, "The insert must declare the Tagged table")
        assert_true(writeTask.meta.isWrite == true, "The insert must be flagged as a write")
        timer.RunPending()

        Tagged:findMany({})
        local readTask = db.scheduler.queues[1].items[db.scheduler.queues[1].head]
        assert_true(readTask.meta.tables["Tagged"] == true, "The select must declare the Tagged table")
        assert_true(readTask.meta.isWrite == false, "The select must not be flagged as a write")
        timer.RunPending()
    end)

    it("leaves the footprint unknown for rawQuery", function()
        sql.ClearMock()
        local db = initTestDB()
        db:rawQuery("SELECT 1", {}, 1)
        local task = db.scheduler.queues[1].items[db.scheduler.queues[1].head]
        assert_true(task.meta == nil or task.meta.tables == nil, "rawQuery cannot know its footprint and must not claim one")
        timer.RunPending()
    end)

    it("classifies transaction control statements without uppercasing the SQL", function()
        sql.ClearMock()
        local db = initTestDB()
        db:execute("BEGIN TRANSACTION", {}, "TX_TEST", nil, nil, 0, { kind = "BEGIN" })
        local task = db.scheduler.queues[0].items[db.scheduler.queues[0].head]
        assert_eq(task.meta.kind, "BEGIN", "BEGIN must be classified from metadata")
        timer.RunPending()
        assert_eq(db.scheduler.activeTx, "TX_TEST", "The scheduler must open the transaction from the metadata kind")
        db:execute("COMMIT", {}, "TX_TEST", nil, nil, 0, { kind = "COMMIT" })
        timer.RunPending()
        assert_true(db.scheduler.activeTx == nil, "COMMIT must close the transaction")
    end)
end)
```

- [ ] **Step 2: Run the test and verify it fails**

Run from `tests/`: `bun run_tests.ts`
Expected: FAIL — `Every task must carry metadata` (`writeTask.meta` is nil).

- [ ] **Step 3: Carry `meta` through the scheduler**

In `lua/spectrumdb/scheduler.lua`, change `enqueue` to accept and store it:

```lua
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
```

In `processQueue`, replace the transaction-keyword interception block (the
`local queryCompleted = false` line through the `end` of the BEGIN/COMMIT
branch, lines ~163-175) with:

```lua
        -- Transaction control is classified at enqueue time (see transaction.lua).
        -- Uppercasing the whole statement on every dispatch was pure waste; only
        -- rawQuery, which has no metadata, still needs a look at the text -- and
        -- then only at its first few characters.
        local kind = task.meta and task.meta.kind
        if not kind then
            local head = string.upper(string.gsub(string.sub(task.sql, 1, 24), "^%s+", ""))
            if string.match(head, "^BEGIN") then
                kind = "BEGIN"
            elseif string.match(head, "^COMMIT") then
                kind = "COMMIT"
            elseif string.match(head, "^ROLLBACK") then
                kind = "ROLLBACK"
            end
        end

        if kind == "BEGIN" then
            self.activeTx = task.txKey or "UNKNOWN_TX"
        elseif kind == "COMMIT" or kind == "ROLLBACK" then
            self.activeTx = nil
            self:mergeDeferredQueue()
        end
```

Delete the two `queryCompleted = true` assignments inside the driver callbacks
(lines ~179 and ~195) — the variable was never read.

- [ ] **Step 4: Pass `meta` from every caller**

In `lua/spectrumdb/database.lua`, widen both entry points:

```lua
-- Internal API for models and transactions. `meta` describes the task's table
-- footprint so the scheduler can lock per-table (see scheduler.lua).
function SpectrumDB:execute(query_str, bindings, txKey, onSuccess, onError, priority, meta)
    self.scheduler:enqueue(query_str, bindings, priority, txKey, onSuccess, onError, meta)
end

-- Escape Hatch for raw queries. We cannot know which tables a raw statement
-- touches, so it carries no footprint and the scheduler treats it
-- conservatively.
function SpectrumDB:rawQuery(query_str, bindings, priority, onSuccess, onError)
    self.scheduler:enqueue(query_str, bindings, priority, nil, onSuccess, onError, nil)
end
```

In `lua/spectrumdb/model.lua`, add this helper just above `resolvePriority`
(line ~309) — note the name `taskMeta`, because `meta` is already used as a
callback parameter name at line 334:

```lua
-- Every scheduled task declares the tables it touches and whether it writes, so
-- the scheduler can hold a per-table lock instead of an instance-global one.
local function taskMeta(model, isWrite)
    return { tables = { [model.name] = true }, isWrite = isWrite }
end
```

Then append `taskMeta(self, <isWrite>)` as the seventh argument to each
`self.db:execute(...)` call in the file:

| Line (pre-edit) | Method | Seventh argument |
| --- | --- | --- |
| 334 | `Model:create` | `taskMeta(self, true)` |
| 389 | `Model:create` fallback SELECT | `taskMeta(self, false)` |
| 440 | `Model:findUnique` | `taskMeta(self, false)` |
| 511 | `Model:findMany` | `taskMeta(self, false)` |
| 555 | `Model:update` | `taskMeta(self, true)` |
| 588 | `Model:updateMany` | `taskMeta(self, true)` |
| 617 | `Model:delete` | `taskMeta(self, true)` |
| 635 | `Model:deleteMany` | `taskMeta(self, true)` |

For example, `Model:updateMany`'s call becomes:

```lua
    end, resolvePriority(self._txKey, args), taskMeta(self, true))
```

In `lua/spectrumdb/transaction.lua`, tag the three control statements:

```lua
    self.db:execute("BEGIN TRANSACTION", {}, txKey, function()
```
becomes
```lua
    self.db:execute("BEGIN TRANSACTION", {}, txKey, function()
```
with its trailing argument list changed from `end, 0)` to
`end, 0, { kind = "BEGIN" })` (line ~74 for BEGIN's error handler close, line
~89 for COMMIT, line ~97 for ROLLBACK). Concretely:

- BEGIN (line 68): the call's final arguments become `..., 0, { kind = "BEGIN" })`
- COMMIT (line 85): `..., 0, { kind = "COMMIT" })`
- ROLLBACK (line 93): `..., 0, { kind = "ROLLBACK" })`

The `tx.execute` proxy at line 71 passes the caller's statement through
unchanged; it stays without metadata for now (Task 6 relies on `task.txKey`, not
on the footprint, for transaction-owned statements).

- [ ] **Step 5: Run the tests and verify they pass**

Run from `tests/`: `bun run_tests.ts`
Expected: PASS.

- [ ] **Step 6: Commit**

```bash
git add lua/spectrumdb/scheduler.lua lua/spectrumdb/database.lua lua/spectrumdb/model.lua lua/spectrumdb/transaction.lua tests/spectrumdb_spec.lua && git commit -m "perf: tag scheduled tasks with their table footprint and drop per-dispatch string.upper"
```

---

### Task 6: Per-table transaction lock

The complaint's core: an economy transaction must stop blocking inventory
reads. Introduces `driver.capabilities`, whose `concurrentSessions` flag decides
whether unrelated *writes* may also proceed.

**Files:**
- Modify: `lua/spectrumdb/scheduler.lua:40-43` (deferral), `:105-120` (dispatch gate), `:163-175` (lock lifecycle)
- Modify: `lua/spectrumdb/transaction.lua:20-60` (accept a declared write-set)
- Modify: `lua/spectrumdb/driver_sqlite.lua:8-16`, `lua/spectrumdb/driver_mysqloo.lua:10-17`, `lua/spectrumdb/driver_tmysql4.lua` (add `capabilities`)
- Modify: `wiki/Client-Transactions.md`
- Test: `tests/spectrumdb_spec.lua` (append a new suite at end of file)

**Interfaces:**
- Consumes: `task.meta.tables`, `task.meta.isWrite`, `task.meta.kind` from Task 5.
- Produces:
  - `Driver.capabilities = { nativePrepared = boolean, concurrentSessions = boolean, blocksMainThread = boolean }` on all three drivers
  - `Scheduler.lockedTables` — `{ [tableName] = true }` while a transaction with a declared write-set runs, `nil` when the footprint is undeclared (global lock, previous behaviour)
  - `Scheduler:_mustDefer(task) -> boolean`
  - `Scheduler:releaseTransactionLock()`
  - `db:transaction({ tables = { "A", "B" } }, func, onSuccess, onError)` — the existing `db:transaction(func, onSuccess, onError)` form is unchanged and keeps the global lock

> **Note for the reviewer of this task:** after Task 6 the declared write-set is
> trusted, not enforced — a transaction that writes outside it silently defeats
> the lock. Enforcement lands in Task 8, which owns the rollback machinery it
> needs. Do not ship Phase 2 without it (Decisions, item 1). The global shim in
> `lua/autorun/spectrumdb_init.lua` also cannot pass the new options form until
> Task 8b; nothing in the repo uses that form before then.

- [ ] **Step 1: Write the failing test**

Append to the end of `tests/spectrumdb_spec.lua`:

```lua
--------------------------------------------------------------------------------
-- PER-TABLE TRANSACTION LOCK
--------------------------------------------------------------------------------
describe("Per-table transaction lock", function()
    local function defineTwoModels(db)
        local Wallet = db:defineModel("Wallet", {
            version = 1,
            schema = {
                id = { type = db.Types.INTEGER, primaryKey = true, autoIncrement = true },
                balance = { type = db.Types.INTEGER, default = 0 }
            },
            migrations = {
                [1] = function(db_mgr)
                    db_mgr:exec("CREATE TABLE Wallet (id INTEGER PRIMARY KEY AUTOINCREMENT, balance INTEGER)")
                end
            }
        })
        local Crate = db:defineModel("Crate", {
            version = 1,
            schema = {
                id = { type = db.Types.INTEGER, primaryKey = true, autoIncrement = true },
                item = { type = db.Types.STRING }
            },
            migrations = {
                [1] = function(db_mgr)
                    db_mgr:exec("CREATE TABLE Crate (id INTEGER PRIMARY KEY AUTOINCREMENT, item TEXT)")
                end
            }
        })
        timer.RunPending()
        return Wallet, Crate
    end

    it("lets a read on an unlocked table run during a transaction", function()
        sql.ClearMock()
        local db = initTestDB()
        local Wallet, Crate = defineTwoModels(db)

        local crateRead = false
        local walletRead = false

        db:transaction({ tables = { "Wallet" } }, function(tx, commit)
            Crate:findMany({}, function() crateRead = true end)
            Wallet:findMany({}, function() walletRead = true end)
            -- Deliberately never commit inside this tick.
        end)

        timer.RunPending()
        timer.RunPending()

        assert_true(crateRead, "A read on an unlocked table must not wait for the transaction")
        assert_false(walletRead, "A read on the locked table must be deferred")
    end)

    it("defers an unrelated write on SQLite, which has one connection", function()
        sql.ClearMock()
        local db = initTestDB()
        local Wallet, Crate = defineTwoModels(db)
        assert_false(db.driver.capabilities.concurrentSessions, "The SQLite driver must not claim concurrent sessions")

        local crateWritten = false

        db:transaction({ tables = { "Wallet" } }, function(tx, commit)
            Crate:create({ data = { item = "hat" } }, function() crateWritten = true end)
        end)

        timer.RunPending()
        timer.RunPending()

        assert_false(crateWritten, "On one connection an unrelated write would be swallowed by the open transaction")
    end)

    it("still locks globally when the transaction declares no tables", function()
        sql.ClearMock()
        local db = initTestDB()
        local Wallet, Crate = defineTwoModels(db)

        local crateRead = false
        db:transaction(function(tx, commit)
            Crate:findMany({}, function() crateRead = true end)
        end)

        timer.RunPending()
        timer.RunPending()

        assert_false(crateRead, "An undeclared transaction keeps the conservative global lock")
    end)
end)
```

- [ ] **Step 2: Run the test and verify it fails**

Run from `tests/`: `bun run_tests.ts`
Expected: FAIL — `attempt to index a nil value (field 'capabilities')`, and the
unlocked-table read never runs.

- [ ] **Step 3: Declare driver capabilities**

In `lua/spectrumdb/driver_sqlite.lua`, add after the `instance.dialect = {...}`
block:

```lua
    -- What this driver can actually do, so the scheduler and the docs stop
    -- guessing. GLua's sql library is one synchronous connection with no
    -- prepare API (see the audit, complaints a and e).
    instance.capabilities = {
        nativePrepared = false,
        concurrentSessions = false,
        blocksMainThread = true
    }
```

In `lua/spectrumdb/driver_mysqloo.lua`, add the same block after its dialect
table:

```lua
    instance.capabilities = {
        nativePrepared = true,
        concurrentSessions = true,
        blocksMainThread = false
    }
```

In `lua/spectrumdb/driver_tmysql4.lua`, add after its dialect table:

```lua
    -- nativePrepared is confirmed against the shipped module in Task 14; until
    -- then we claim only what the escaped-Query path guarantees.
    instance.capabilities = {
        nativePrepared = false,
        concurrentSessions = true,
        blocksMainThread = false
    }
```

- [ ] **Step 4: Implement the per-table lock**

In `lua/spectrumdb/scheduler.lua`, add `instance.lockedTables = nil` to
`Scheduler.new` next to `instance.activeTx = nil`, then add this predicate above
`Scheduler:enqueue`:

```lua
-- Decides whether a task has to wait for the running transaction. The lock is
-- per-table: an economy transaction on Wallet must not stall inventory reads
-- (see the audit, complaint b).
function Scheduler:_mustDefer(task)
    if not self.activeTx then return false end
    if task.txKey == self.activeTx then return false end

    -- No declared write-set (or no footprint on the task) means we cannot prove
    -- the task is independent, so we keep the old conservative behaviour.
    if not self.lockedTables then return true end

    local tables = task.meta and task.meta.tables
    if not tables then return true end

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
```

Replace the deferral check inside `enqueue` (the old
`if self.activeTx and txKey ~= self.activeTx then` block) with:

```lua
    if self:_mustDefer(task) then
        table.insert(self.deferredQueue, task)
        return
    end
```

Replace the transaction gate in `dequeueTask` (the `if self.activeTx then ...
return nil end` block, lines ~105-120) with one that lets non-conflicting tasks
through:

```lua
    -- A transaction is running. Priority 0 tasks belonging to it always go
    -- first; anything else runs only if _mustDefer says it is independent.
    if self.activeTx then
        local q = self.queues[0]
        while q.head <= q.tail do
            local task = q.items[q.head]
            if task and not task.processed and task.txKey == self.activeTx then
                task.processed = true
                q.items[q.head] = nil
                q.head = q.head + 1
                return task
            end
            q.head = q.head + 1
        end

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
```

In `processQueue`, set and clear the locked set alongside `activeTx`:

```lua
        if kind == "BEGIN" then
            self.activeTx = task.txKey or "UNKNOWN_TX"
            self.lockedTables = task.meta and task.meta.tables or nil
        elseif kind == "COMMIT" or kind == "ROLLBACK" then
            self:releaseTransactionLock()
        end
```

And add the release helper next to `Scheduler:resume`:

```lua
function Scheduler:releaseTransactionLock()
    self.activeTx = nil
    self.lockedTables = nil
    self:mergeDeferredQueue()
end
```

- [ ] **Step 5: Accept a declared write-set in the coordinator**

In `lua/spectrumdb/transaction.lua`, change `TransactionCoordinator:transaction`
to accept an optional options table first, and thread the tables through
`_begin`:

```lua
-- db:transaction(func, onSuccess, onError)                       -- global lock
-- db:transaction({ tables = {"Wallet"} }, func, onSuccess, onError) -- per-table lock
function TransactionCoordinator:transaction(optsOrFunc, funcOrOnSuccess, onSuccessOrOnError, maybeOnError)
    local opts, func, onSuccess, onError

    if type(optsOrFunc) == "table" then
        opts, func, onSuccess, onError = optsOrFunc, funcOrOnSuccess, onSuccessOrOnError, maybeOnError
    else
        opts, func, onSuccess, onError = nil, optsOrFunc, funcOrOnSuccess, onSuccessOrOnError
    end

    local declaredTables = nil
    if opts and opts.tables then
        declaredTables = {}
        for _, name in ipairs(opts.tables) do declaredTables[name] = true end
    end

    onSuccess = onSuccess or function() end
    onError = onError or function(err)
        self.db.logger:error(err.message or "Transaction Error", err.traceback or debug.traceback())
    end

    if self._funcDepth > 0 then
        onError({
            code = "SPECTRUM_NESTED_TRANSACTION_ERROR",
            message = "Nested transactions are not supported by SpectrumDB."
        })
        return
    end

    if self.db.scheduler.activeTx then
        table.insert(self._queue, { tables = declaredTables, func = func, onSuccess = onSuccess, onError = onError })
        return
    end

    self:_begin(func, onSuccess, onError, declaredTables)
end
```

Update `_processQueue` to pass the stored tables through:

```lua
    if nextTx then
        self:_begin(nextTx.func, nextTx.onSuccess, nextTx.onError, nextTx.tables)
    end
```

Change `_begin`'s signature to
`function TransactionCoordinator:_begin(func, onSuccess, onError, declaredTables)`,
set the scheduler's locked set optimistically next to the existing
`self.db.scheduler.activeTx = txKey`:

```lua
    self.db.scheduler.activeTx = txKey
    self.db.scheduler.lockedTables = declaredTables
```

and pass the tables on the BEGIN statement so the scheduler re-applies them when
the task actually dispatches:

```lua
    self.db:execute("BEGIN TRANSACTION", {}, txKey, function()
```
…with its final arguments becoming `end, 0, { kind = "BEGIN", tables = declaredTables })`.

In the BEGIN error handler, replace `self.db.scheduler.activeTx = nil` with
`self.db.scheduler:releaseTransactionLock()`.

Finally, in `lua/spectrumdb/database.lua`, forward the extra argument:

```lua
function SpectrumDB:transaction(optsOrFunc, funcOrOnSuccess, onSuccessOrOnError, maybeOnError)
    self.txCoordinator:transaction(optsOrFunc, funcOrOnSuccess, onSuccessOrOnError, maybeOnError)
end
```

- [ ] **Step 6: Run the tests and verify they pass**

Run from `tests/`: `bun run_tests.ts`
Expected: PASS, including the pre-existing transaction suites.

- [ ] **Step 7: Document the lock semantics**

In `wiki/Client-Transactions.md`, add:

```markdown
## What a transaction blocks

A transaction holds a lock for as long as it is open. Declare the tables it
writes and the lock covers only those:

```lua
db:transaction({ tables = { "Wallet", "Ledger" } }, function(tx, commit, rollback)
    -- ...
    commit()
end)
```

With a declared write-set:

- reads on other tables run normally while the transaction is open;
- reads on `Wallet` or `Ledger` wait for it;
- writes on other tables wait too **on SQLite**, because GLua's `sql` library
  has one connection and a stray write would be captured by the open
  transaction. On MySQL (mysqloo/tmysql4) the transaction is pinned to its own
  pool connection, so unrelated writes proceed.

Without a declared write-set, `db:transaction(func, ...)` keeps the
conservative behaviour: every other query in the instance waits.
```

- [ ] **Step 8: Commit**

```bash
git add lua/spectrumdb/scheduler.lua lua/spectrumdb/transaction.lua lua/spectrumdb/database.lua lua/spectrumdb/driver_sqlite.lua lua/spectrumdb/driver_mysqloo.lua lua/spectrumdb/driver_tmysql4.lua wiki/Client-Transactions.md tests/spectrumdb_spec.lua && git commit -m "perf: scope the transaction lock to declared tables instead of the whole instance"
```

---

### Task 7: Pin transactions to one pool connection

Both pooled drivers round-robin every statement across connections, so a
transaction's BEGIN, writes and COMMIT currently land on different sockets. This
is a correctness bug in its own right and the precondition for letting unrelated
writes through on MySQL.

**Files:**
- Modify: `lua/spectrumdb/driver_mysqloo.lua:89-112` (`_acquireConnection`, `execute`)
- Modify: `lua/spectrumdb/driver_tmysql4.lua:31-53` (same two functions)
- Modify: `lua/spectrumdb/driver_sqlite.lua:48` (accept and ignore `opts`, no-op `releaseSession`)
- Modify: `lua/spectrumdb/scheduler.lua:178` (pass the session, release it on COMMIT/ROLLBACK)
- Test: `tests/spectrumdb_spec.lua` (append a new suite at end of file)

**Interfaces:**
- Consumes: `task.meta.kind` (Task 5), `Scheduler:releaseTransactionLock` (Task 6).
- Produces:
  - `Driver:execute(query_str, bindings, onSuccess, onError, opts)` on all three drivers; `opts = { session = <string> | nil }`
  - `Driver:releaseSession(sessionKey)` on all three drivers
  - `Driver.sessions` — `{ [sessionKey] = poolSlot }` on the pooled drivers

- [ ] **Step 1: Write the failing test**

Append to the end of `tests/spectrumdb_spec.lua`. It uses a fake pooled driver
rather than a real MySQL connection, so it runs in the harness:

```lua
--------------------------------------------------------------------------------
-- TRANSACTION SESSION PINNING
--------------------------------------------------------------------------------
describe("Transaction session pinning", function()
    -- A minimal round-robin driver standing in for mysqloo/tmysql4: it records
    -- which connection each statement went to.
    local function makePooledDriver(db)
        local driver = {
            db = db,
            dialect = db.driver.dialect,
            capabilities = { nativePrepared = true, concurrentSessions = true, blocksMainThread = false },
            pool = { { id = 1 }, { id = 2 }, { id = 3 } },
            sessions = {},
            nextPoolIndex = 1,
            usedBy = {}
        }

        function driver:_acquireConnection(sessionKey)
            if sessionKey and self.sessions[sessionKey] then
                return self.sessions[sessionKey]
            end
            local slot = self.pool[self.nextPoolIndex]
            self.nextPoolIndex = (self.nextPoolIndex % #self.pool) + 1
            if sessionKey then self.sessions[sessionKey] = slot end
            return slot
        end

        function driver:releaseSession(sessionKey)
            if sessionKey then self.sessions[sessionKey] = nil end
        end

        function driver:execute(query_str, bindings, onSuccess, onError, opts)
            local slot = self:_acquireConnection(opts and opts.session)
            table.insert(self.usedBy, { sql = query_str, slot = slot.id })
            onSuccess({}, {})
        end

        return driver
    end

    it("runs every statement of a transaction on one connection", function()
        sql.ClearMock()
        local db = initTestDB()
        db.driver = makePooledDriver(db)

        db:transaction({ tables = { "Ledger" } }, function(tx, commit)
            tx:execute("UPDATE Ledger SET balance = 1", {})
            tx:execute("UPDATE Ledger SET balance = 2", {})
            commit()
        end)
        timer.RunPending()
        timer.RunPending()

        local slots = {}
        for _, entry in ipairs(db.driver.usedBy) do
            slots[entry.slot] = true
        end

        local distinct = 0
        for _ in pairs(slots) do distinct = distinct + 1 end
        assert_eq(distinct, 1, "A transaction must not be spread across pool connections")
        assert_true(#db.driver.usedBy >= 4, "BEGIN, both updates and COMMIT should all have run")
    end)

    it("releases the pinned connection after COMMIT", function()
        sql.ClearMock()
        local db = initTestDB()
        db.driver = makePooledDriver(db)

        db:transaction({ tables = { "Ledger" } }, function(tx, commit)
            tx:execute("UPDATE Ledger SET balance = 1", {})
            commit()
        end)
        timer.RunPending()
        timer.RunPending()

        local stillPinned = false
        for _ in pairs(db.driver.sessions) do stillPinned = true end
        assert_false(stillPinned, "The pool slot must go back to the pool after COMMIT")
    end)
end)
```

- [ ] **Step 2: Run the test and verify it fails**

Run from `tests/`: `bun run_tests.ts`
Expected: FAIL — `A transaction must not be spread across pool connections`
(the scheduler never passes `opts`, so every statement round-robins).

- [ ] **Step 3: Pass the session from the scheduler**

In `lua/spectrumdb/scheduler.lua`, give the driver call an `opts` argument, and
release the session once the control statement completes. Replace the
`self.db.driver:execute(task.sql, task.bindings, function(...)` line with:

```lua
        -- Statements belonging to a transaction must all run on the same
        -- connection; pooled drivers pin a slot to this session key.
        local execOpts = task.txKey and { session = task.txKey } or nil

        if kind == "COMMIT" or kind == "ROLLBACK" then
            local releasingKey = task.txKey
            local originalSuccess, originalError = task.onSuccess, task.onError
            task.onSuccess = function(...)
                if self.db.driver.releaseSession then self.db.driver:releaseSession(releasingKey) end
                if originalSuccess then originalSuccess(...) end
            end
            task.onError = function(err)
                if self.db.driver.releaseSession then self.db.driver:releaseSession(releasingKey) end
                if originalError then originalError(err) end
            end
        end

        self.db.driver:execute(task.sql, task.bindings, function(...)
```

and append `execOpts` as the driver call's final argument — the closing line of
that call becomes:

```lua
        end, execOpts)
```

- [ ] **Step 4: Implement pinning in the real drivers**

In `lua/spectrumdb/driver_mysqloo.lua`, add `instance.sessions = {}` to
`MySQLOODriver.new`, then change `_acquireConnection` and `execute`:

```lua
function MySQLOODriver:_acquireConnection(sessionKey)
    -- A pinned session always gets its own slot back, so a transaction's BEGIN,
    -- statements and COMMIT share one connection.
    if sessionKey then
        local pinned = self.sessions[sessionKey]
        if pinned and pinned.conn and not pinned.reconnecting then
            return pinned
        end
    end

    local poolLen = #self.pool
    if poolLen == 0 then return nil end

    for _ = 1, poolLen do
        local idx = self.nextPoolIndex
        self.nextPoolIndex = (self.nextPoolIndex % poolLen) + 1
        local slot = self.pool[idx]
        if slot.conn and not slot.reconnecting then
            if sessionKey then self.sessions[sessionKey] = slot end
            return slot
        end
    end
    return nil
end

function MySQLOODriver:releaseSession(sessionKey)
    if sessionKey then self.sessions[sessionKey] = nil end
end
```

and in `execute`, take the new parameter and use it:

```lua
function MySQLOODriver:execute(query_str, bindings, onSuccess, onError, opts)
```
```lua
    local slot = self:_acquireConnection(opts and opts.session)
```

Apply the identical change to `lua/spectrumdb/driver_tmysql4.lua`
(`instance.sessions = {}` in `new`, the `sessionKey` branch in
`_acquireConnection`, `releaseSession`, and the `opts` parameter on `execute`).

In `lua/spectrumdb/driver_sqlite.lua`, accept and ignore the parameter so the
interface is uniform:

```lua
function SQLiteDriver:execute(query_str, bindings, onSuccess, onError, opts)
    -- opts.session is ignored: GLua's sql library has exactly one connection.
```

and add:

```lua
function SQLiteDriver:releaseSession(_) end
```

- [ ] **Step 5: Run the tests and verify they pass**

Run from `tests/`: `bun run_tests.ts`
Expected: PASS.

- [ ] **Step 6: Allow unrelated MySQL writes through the lock**

This is the payoff: with sessions pinned, `_mustDefer`'s
`concurrentSessions` clause from Task 6 is now safe on MySQL and needs no
change. Add a regression test to the "Per-table transaction lock" suite proving
it, appended inside that `describe` block:

```lua
    it("lets an unrelated write run during a transaction when the driver has sessions", function()
        sql.ClearMock()
        local db = initTestDB()
        db.driver.capabilities.concurrentSessions = true

        local Wallet, Crate = defineTwoModels(db)
        local crateWritten = false

        db:transaction({ tables = { "Wallet" } }, function(tx, commit)
            Crate:create({ data = { item = "hat" } }, function() crateWritten = true end)
        end)

        timer.RunPending()
        timer.RunPending()

        assert_true(crateWritten, "With per-session connections an unrelated write must not wait")
    end)
```

Run from `tests/`: `bun run_tests.ts`
Expected: PASS.

- [ ] **Step 7: Commit**

```bash
git add lua/spectrumdb/driver_mysqloo.lua lua/spectrumdb/driver_tmysql4.lua lua/spectrumdb/driver_sqlite.lua lua/spectrumdb/scheduler.lua tests/spectrumdb_spec.lua && git commit -m "fix: pin a transaction to a single pool connection instead of round-robining its statements"
```

---

### Task 8: Transaction watchdog and write-set enforcement

Two ways a transaction can hold a lock it should not, both ending in the same
forced rollback:

- Nothing currently bounds how long a transaction may hold the lock. One addon
  that forgets `commit()` stalls every table it declared — or, without a
  declared write-set, the whole instance — until map change.
- After Task 6 the declared write-set is trusted. A transaction that declares
  `{ "Wallet" }` and then writes `Crate` leaves `Crate` unlocked, so a
  concurrent reader sees uncommitted rows that may roll back. Per Decisions
  item 1, that write is refused and the transaction is aborted.

**Files:**
- Modify: `lua/spectrumdb/scheduler.lua` (record lock acquisition time, check it each tick)
- Modify: `lua/spectrumdb/transaction.lua` (expose the owner traceback for the log)
- Modify: `wiki/Client-Transactions.md`
- Test: `tests/spectrumdb_spec.lua` (append a new suite at end of file)

**Interfaces:**
- Consumes: `Scheduler:releaseTransactionLock` (Task 6), `Scheduler.activeTx`, `Driver:execute(..., opts)` and `Driver:releaseSession(sessionKey)` (Task 7).
- Produces:
  - `Scheduler.txStartedAt` — `SysTime()` when the lock was taken
  - `Scheduler.txOwner` — `{ txKey = string, traceback = string, onTimeout = function }`
  - `Scheduler:checkTransactionTimeout() -> boolean` — called at the top of `processQueue`
  - `Scheduler:failTasksForTx(txKey, err)`
  - `Scheduler:abortTransaction(err)` — forced ROLLBACK, lock release, pending statements failed
  - `Scheduler:_undeclaredWrite(task) -> tableName|nil`
  - config `TransactionTimeout` (seconds, default 5.0; `0` disables)

- [ ] **Step 1: Write the failing test**

Append to the end of `tests/spectrumdb_spec.lua`:

```lua
--------------------------------------------------------------------------------
-- TRANSACTION WATCHDOG
--------------------------------------------------------------------------------
describe("Transaction watchdog", function()
    it("rolls back and releases the lock when a transaction overruns", function()
        sql.ClearMock()
        local db = initTestDBWith({ TransactionTimeout = 0.05 })
        local Held = db:defineModel("Held", {
            version = 1,
            schema = {
                id = { type = db.Types.INTEGER, primaryKey = true, autoIncrement = true },
                v = { type = db.Types.INTEGER, default = 0 }
            },
            migrations = {
                [1] = function(db_mgr)
                    db_mgr:exec("CREATE TABLE Held (id INTEGER PRIMARY KEY AUTOINCREMENT, v INTEGER)")
                end
            }
        })
        timer.RunPending()

        local failure = nil
        db:transaction({ tables = { "Held" } }, function(tx, commit)
            -- Never commits.
        end, function() end, function(err) failure = err end)

        timer.RunPending()
        assert_true(db.scheduler.activeTx ~= nil, "The transaction should be holding the lock")

        -- The mocked SysTime advances 1 ms per call, so a handful of ticks
        -- pushes us past the 50 ms timeout.
        for _ = 1, 80 do
            db.scheduler:checkTransactionTimeout()
        end
        timer.RunPending()

        assert_true(db.scheduler.activeTx == nil, "The watchdog must release the lock")
        assert_true(failure ~= nil, "The overrunning transaction must be reported as failed")
        assert_eq(failure.code, "SPECTRUM_TRANSACTION_TIMEOUT", "Timeout must have its own error code")
    end)

    it("does not fire when the timeout is disabled", function()
        sql.ClearMock()
        local db = initTestDBWith({ TransactionTimeout = 0 })
        db.scheduler.activeTx = "TX_NEVER"
        db.scheduler.txStartedAt = SysTime() - 100

        db.scheduler:checkTransactionTimeout()

        assert_eq(db.scheduler.activeTx, "TX_NEVER", "TransactionTimeout = 0 must disable the watchdog")
    end)
end)

--------------------------------------------------------------------------------
-- WRITE-SET ENFORCEMENT
--------------------------------------------------------------------------------
describe("Write-set enforcement", function()
    local function defineEnforcedModels(db)
        local Purse = db:defineModel("Purse", {
            version = 1,
            schema = {
                id = { type = db.Types.INTEGER, primaryKey = true, autoIncrement = true },
                balance = { type = db.Types.INTEGER, default = 0 }
            },
            migrations = {
                [1] = function(db_mgr)
                    db_mgr:exec("CREATE TABLE Purse (id INTEGER PRIMARY KEY AUTOINCREMENT, balance INTEGER)")
                end
            }
        })
        local Box = db:defineModel("Box", {
            version = 1,
            schema = {
                id = { type = db.Types.INTEGER, primaryKey = true, autoIncrement = true },
                item = { type = db.Types.STRING }
            },
            migrations = {
                [1] = function(db_mgr)
                    db_mgr:exec("CREATE TABLE Box (id INTEGER PRIMARY KEY AUTOINCREMENT, item TEXT)")
                end
            }
        })
        timer.RunPending()
        return Purse, Box
    end

    it("refuses a write to a table the transaction did not declare", function()
        sql.ClearMock()
        local db = initTestDB()
        local Purse, Box = defineEnforcedModels(db)

        local writeError = nil
        local txError = nil

        db:transaction({ tables = { "Purse" } }, function(tx, commit)
            tx.Box:create({ data = { item = "hat" } }, function() end, function(err) writeError = err end)
        end, function() end, function(err) txError = err end)

        timer.RunPending()
        timer.RunPending()

        assert_true(writeError ~= nil, "The undeclared write must be refused")
        assert_eq(writeError.code, "SPECTRUM_VALIDATION_ERROR", "Refusal must use the validation error code")
        assert_true(string.find(writeError.message, "Box", 1, true) ~= nil, "The error must name the undeclared table")
        assert_true(txError ~= nil, "The transaction itself must fail, not continue with a half-applied write")
        assert_true(db.scheduler.activeTx == nil, "The aborted transaction must release its lock")
    end)

    it("allows a write to a declared table", function()
        sql.ClearMock()
        local db = initTestDB()
        local Purse, Box = defineEnforcedModels(db)

        local writeError = nil
        local committed = false

        db:transaction({ tables = { "Purse", "Box" } }, function(tx, commit)
            tx.Box:create({ data = { item = "hat" } }, function() end, function(err) writeError = err end)
            commit()
        end, function() committed = true end)

        for _ = 1, 5 do timer.RunPending() end

        assert_true(writeError == nil, "A declared write must not be refused")
        assert_true(committed, "The transaction must commit normally")
    end)

    it("does not enforce anything when no write-set was declared", function()
        sql.ClearMock()
        local db = initTestDB()
        local Purse, Box = defineEnforcedModels(db)

        local writeError = nil
        db:transaction(function(tx, commit)
            tx.Box:create({ data = { item = "hat" } }, function() end, function(err) writeError = err end)
            commit()
        end)

        for _ = 1, 5 do timer.RunPending() end

        assert_true(writeError == nil, "The undeclared form keeps the global lock and enforces nothing")
    end)
end)
```

- [ ] **Step 2: Run the test and verify it fails**

Run from `tests/`: `bun run_tests.ts`
Expected: FAIL — `attempt to call a nil value (method 'checkTransactionTimeout')`.

- [ ] **Step 3: Implement the watchdog**

In `lua/spectrumdb/scheduler.lua`, record the acquisition when the lock is
taken. In `processQueue`'s BEGIN branch:

```lua
        if kind == "BEGIN" then
            self.activeTx = task.txKey or "UNKNOWN_TX"
            self.lockedTables = task.meta and task.meta.tables or nil
            self.txStartedAt = SysTime()
            self.txOwner = task.meta and task.meta.owner or nil
        elseif kind == "COMMIT" or kind == "ROLLBACK" then
            self:releaseTransactionLock()
        end
```

Clear it in `releaseTransactionLock`:

```lua
function Scheduler:releaseTransactionLock()
    self.activeTx = nil
    self.lockedTables = nil
    self.txStartedAt = nil
    self.txOwner = nil
    self:mergeDeferredQueue()
end
```

Add the check itself:

```lua
-- Kill the running transaction, tell everyone waiting on it, and free what it
-- was blocking. Shared by the watchdog below and by write-set enforcement
-- (Task 8 Step 5) -- both need exactly this sequence.
function Scheduler:abortTransaction(err)
    local txKey = self.activeTx
    if not txKey then return false end

    local owner = self.txOwner
    self:releaseTransactionLock()

    -- Any statement still queued for the dead transaction can never succeed.
    self:failTasksForTx(txKey, err)

    self.db.driver:execute("ROLLBACK", {}, function() end, function() end, { session = txKey })
    if self.db.driver.releaseSession then self.db.driver:releaseSession(txKey) end

    if owner and owner.onAbort then owner.onAbort(err) end
    return true
end

-- A transaction that never commits would otherwise hold its lock until map
-- change.
function Scheduler:checkTransactionTimeout()
    if not self.activeTx or not self.txStartedAt then return false end

    local timeout = self.db.config.TransactionTimeout
    if timeout == nil then timeout = 5.0 end
    if timeout <= 0 then return false end

    if SysTime() - self.txStartedAt < timeout then return false end

    local owner = self.txOwner
    self.db.logger:error(
        string.format("Transaction %s exceeded TransactionTimeout (%.2fs) and was rolled back", tostring(self.activeTx), timeout),
        owner and owner.traceback or "no traceback recorded"
    )

    return self:abortTransaction({
        code = "SPECTRUM_TRANSACTION_TIMEOUT",
        message = "Transaction exceeded TransactionTimeout and was rolled back."
    })
end

function Scheduler:failTasksForTx(txKey, err)
    for p = 0, 2 do
        local q = self.queues[p]
        for i = q.head, q.tail do
            local task = q.items[i]
            if task and not task.processed and task.txKey == txKey then
                task.processed = true
                q.items[i] = nil
                if task.onError then task.onError(err) end
            end
        end
    end
end
```

Call it at the top of `processQueue`, right after the `self.running = true`
line:

```lua
    self:checkTransactionTimeout()
```

- [ ] **Step 4: Give the watchdog an owner to report to**

In `lua/spectrumdb/transaction.lua`, pass the caller's traceback and error
callback along with the BEGIN metadata. In `_begin`, change the BEGIN metadata
table to:

```lua
    end, 0, {
        kind = "BEGIN",
        tables = declaredTables,
        owner = {
            txKey = txKey,
            traceback = debug.traceback("Transaction opened here", 2),
            onAbort = wrappedOnError
        }
    })
```

`wrappedOnError` is already defined above in `_begin`; it calls the caller's
`onError` and then drains the queued transactions, which is exactly what a
forced abort should do.

- [ ] **Step 5: Enforce the declared write-set**

In `lua/spectrumdb/scheduler.lua`, add the check next to `_mustDefer`:

```lua
-- The declared write-set is a promise; this is the check. A transaction writing
-- outside what it declared leaves that table unlocked while its rows are
-- uncommitted, so a concurrent reader would see something that may roll back.
-- We refuse the statement instead (Decisions, item 1).
function Scheduler:_undeclaredWrite(task)
    if not self.activeTx or task.txKey ~= self.activeTx then return nil end
    if not self.lockedTables then return nil end -- undeclared transactions keep the global lock

    local meta = task.meta
    if not meta or not meta.isWrite or not meta.tables then return nil end

    for name in pairs(meta.tables) do
        if not self.lockedTables[name] then return name end
    end
    return nil
end
```

and hook it into `enqueue`, immediately before the `_mustDefer` check:

```lua
    local undeclared = self:_undeclaredWrite(task)
    if undeclared then
        local err = {
            code = "SPECTRUM_VALIDATION_ERROR",
            table = undeclared,
            message = string.format(
                "Transaction wrote to '%s', which it did not declare. Pass it in db:transaction({ tables = { ... } }).",
                undeclared)
        }
        if onError then onError(err) end
        self:abortTransaction(err)
        return
    end
```

Statements sent through the raw `tx:execute(...)` proxy carry no footprint, so
they cannot be checked and are trusted — document that in the next step.

- [ ] **Step 6: Run the tests and verify they pass**

Run from `tests/`: `bun run_tests.ts`
Expected: PASS, including both the watchdog and write-set enforcement suites.

- [ ] **Step 7: Document it**

Append to `wiki/Client-Transactions.md`:

```markdown
## Transaction timeout

A transaction that has not committed or rolled back within `TransactionTimeout`
seconds (default `5`) is rolled back for you. Its pending statements fail with
`SPECTRUM_TRANSACTION_TIMEOUT`, its `onError` callback fires, and everything it
was blocking resumes. The server log records the traceback of the call that
opened it, so you can find the addon that forgot to call `commit()`.

Set `TransactionTimeout = 0` in the instance config to disable the watchdog.

## Declare every table you write

When you declare a write-set, it is enforced. Writing to a table you did not
declare fails that statement with `SPECTRUM_VALIDATION_ERROR` and rolls the
whole transaction back:

```lua
db:transaction({ tables = { "Wallet" } }, function(tx, commit, rollback)
    tx.Wallet:update({ where = { id = 1 }, data = { balance = 10 } })  -- fine
    tx.Crate:create({ data = { item = "hat" } })                        -- refused, aborts the transaction
end)
```

This is deliberate: an undeclared write leaves its table unlocked while holding
uncommitted rows, so another addon could read data that is about to disappear.
Declaring the table is the fix, not catching the error.

Statements sent through the raw `tx:execute("...", ...)` proxy carry no table
information, so they cannot be checked. They are trusted — if you use the raw
proxy inside a transaction, the write-set you declared is your responsibility.
```

- [ ] **Step 8: Commit**

```bash
git add lua/spectrumdb/scheduler.lua lua/spectrumdb/transaction.lua wiki/Client-Transactions.md tests/spectrumdb_spec.lua && git commit -m "feat: bound transactions with TransactionTimeout and enforce their declared write-set"
```

---
### Task 8b: Global shim and the in-repo addons

The four addons in this repository all call the global
`SpectrumDB.transaction(func, ...)` helper, and that shim dispatches on
`type(selfOrFunc) == "function"` — so the new options-table form falls into its
instance-method branch and is treated as `self`. Fix the shim, then make the
addons declare their write-sets so they demonstrate the feature instead of
sitting on the conservative global lock (Decisions, item 3).

**Files:**
- Modify: `lua/autorun/spectrumdb_init.lua:60-75` (the `SpectrumDB.transaction` shim)
- Modify: `spectrumdb-economy/lua/sdb_economy/commands.lua:98`, `:167`, `:203`
- Modify: `spectrumdb-adminlog/lua/sdb_adminlog/commands.lua:57`
- Modify: `spectrumdb-playerstats/lua/sdb_playerstats/hooks.lua:23`, `:76`
- Test: `tests/spectrumdb_spec.lua` (append a new suite at end of file)

**Interfaces:**
- Consumes: `db:transaction(optsOrFunc, ...)` (Task 6), write-set enforcement (Task 8).
- Produces: `SpectrumDB.transaction({ tables = { ... } }, func, onSuccess, onError)` working through the global shim.

- [ ] **Step 1: Write the failing test**

Append to the end of `tests/spectrumdb_spec.lua` (last suite in the file — it
defines the `SpectrumDB` global, so nothing should run after it):

```lua
--------------------------------------------------------------------------------
-- GLOBAL SHIM
--------------------------------------------------------------------------------
describe("Global shim", function()
    it("passes a declared write-set through to the coordinator", function()
        sql.ClearMock()
        SERVER = true
        include("autorun/spectrumdb_init.lua")

        SpectrumDB.defineModel("ShimModel", {
            version = 1,
            schema = {
                id = { type = SpectrumDB.Types.INTEGER, primaryKey = true, autoIncrement = true },
                name = { type = SpectrumDB.Types.STRING }
            },
            migrations = {
                [1] = function(db_mgr)
                    db_mgr:exec("CREATE TABLE ShimModel (id INTEGER PRIMARY KEY AUTOINCREMENT, name TEXT)")
                end
            }
        })
        timer.RunPending()

        local instance = SpectrumDB.Models.ShimModel.db
        local opened = false
        local lockedDuringTx = nil

        SpectrumDB.transaction({ tables = { "ShimModel" } }, function(tx, commit)
            opened = true
            lockedDuringTx = instance.scheduler.lockedTables
            commit()
        end)

        for _ = 1, 5 do timer.RunPending() end

        assert_true(opened, "The options form must reach the coordinator through the shim")
        assert_true(lockedDuringTx ~= nil, "The shim must forward the declared tables, not swallow them")
        assert_true(lockedDuringTx["ShimModel"] == true, "The declared table must be the one locked")
    end)

    it("still accepts the plain function form", function()
        sql.ClearMock()
        SERVER = true
        include("autorun/spectrumdb_init.lua")

        local opened = false
        SpectrumDB.transaction(function(tx, commit)
            opened = true
            commit()
        end)

        for _ = 1, 5 do timer.RunPending() end
        assert_true(opened, "The historical global form must keep working")
    end)
end)
```

- [ ] **Step 2: Run the test and verify it fails**

Run from `tests/`: `bun run_tests.ts`
Expected: FAIL — the options table is treated as `self`, so the transaction
never opens and `opened` stays false.

- [ ] **Step 3: Fix the shim**

In `lua/autorun/spectrumdb_init.lua`, replace the whole
`function SpectrumDB.transaction(...)` block with:

```lua
    local originalTransaction = SpectrumDB.transaction
    -- Accepted forms:
    --   SpectrumDB.transaction(func, onSuccess, onError)
    --   SpectrumDB.transaction({ tables = { ... } }, func, onSuccess, onError)
    --   SpectrumDB.transaction(SpectrumDB, ...)  /  SpectrumDB:transaction(...)
    --   db:transaction(...)                      -- real instance, passed straight through
    function SpectrumDB.transaction(arg1, arg2, arg3, arg4, arg5)
        -- SpectrumDB:transaction(...) -- strip the class and re-dispatch.
        if arg1 == SpectrumDB then
            return SpectrumDB.transaction(arg2, arg3, arg4, arg5)
        end

        -- An options table declares `tables`; a SpectrumDB instance never does.
        local isOptions = type(arg1) == "table" and arg1.tables ~= nil
        if type(arg1) ~= "function" and not isOptions then
            return originalTransaction(arg1, arg2, arg3, arg4, arg5)
        end

        if not defaultGlobalInstance then
            defaultGlobalInstance = SpectrumDB.new({ driver = "sqlite", _isGlobalShim = true })
            defaultGlobalInstance.models = SpectrumDB.Models
        end

        if isOptions then
            return defaultGlobalInstance:transaction(arg1, arg2, arg3, arg4)
        end
        return defaultGlobalInstance:transaction(arg1, arg2, arg3)
    end
```

- [ ] **Step 4: Run the tests and verify they pass**

Run from `tests/`: `bun run_tests.ts`
Expected: PASS.

- [ ] **Step 5: Declare the addons' write-sets**

Each of these transactions writes exactly two tables. Change the opening call
only; the bodies are untouched.

`spectrumdb-economy/lua/sdb_economy/commands.lua` — all three sites (`sdb_pay`
at line 98, the grant command at 167, the take command at 203):

```lua
            SpectrumDB.transaction({ tables = { "EconomyAccount", "EconomyTransaction" } }, function(tx, commit, rollback)
```

`spectrumdb-adminlog/lua/sdb_adminlog/commands.lua:57` (`recordCase`):

```lua
        SpectrumDB.transaction({ tables = { "AdminPlayer", "AdminCase" } }, function(tx, commit, rollback)
```

`spectrumdb-playerstats/lua/sdb_playerstats/hooks.lua:23` (connect) and `:76`
(disconnect) — both touch the same pair:

```lua
        SpectrumDB.transaction({ tables = { "PlayerStat", "PlayerSession" } }, function(tx, commit, rollback)
```

`spectrumdb-serverlog` opens no transaction and needs no change.

Match the existing indentation at each site — the economy and playerstats calls
sit at different nesting depths.

- [ ] **Step 6: Verify the declarations against the bodies**

Write-set enforcement (Task 8) turns a wrong declaration into a hard failure, so
check each body once by eye: every `tx.<Model>:create`, `:update`, `:delete`,
`:updateMany`, `:deleteMany` and `:upsert` must name a model listed in that
call's `tables`. Reads (`findUnique`, `findMany`) do not need declaring.

```bash
grep -n "tx\.[A-Za-z]*:\(create\|update\|delete\|updateMany\|deleteMany\|upsert\)" spectrumdb-economy/lua/sdb_economy/commands.lua spectrumdb-adminlog/lua/sdb_adminlog/commands.lua spectrumdb-playerstats/lua/sdb_playerstats/hooks.lua
```

Every model named in that output must appear in the `tables` list of its
enclosing transaction.

- [ ] **Step 7: Run the tests and commit**

Run from `tests/`: `bun run_tests.ts`
Expected: PASS.

```bash
git add lua/autorun/spectrumdb_init.lua spectrumdb-economy spectrumdb-adminlog spectrumdb-playerstats tests/spectrumdb_spec.lua && git commit -m "fix: accept declared write-sets through the global shim and declare them in the bundled addons"
```

---

# Phase 3 — Main-thread blocking (complaint a)

### Task 9: Query cost tracking and predictive tick budgeting

The budget is currently checked *after* a query returns, so a 40 ms query
overshoots by 40 ms before anything notices. Learn each statement's cost and
refuse to start one that will not fit in what is left of the tick.

**Files:**
- Create: `lua/spectrumdb/query_stats.lua`
- Modify: `lua/spectrumdb/database.lua` (instantiate it), `lua/spectrumdb/scheduler.lua` (consult and record)
- Test: `tests/spectrumdb_spec.lua` (append a new suite at end of file)

**Interfaces:**
- Consumes: `Scheduler.queues`, `task.priority` (existing), `task.meta` (Task 5).
- Produces:
  - `QueryStats.new(config) -> stats`
  - `QueryStats.fingerprint(sql) -> string` (static; strips string literals and numbers)
  - `QueryStats:keyFor(sql) -> string` (memoized fingerprint, bounded to 512 entries)
  - `QueryStats:record(key, duration)`
  - `QueryStats:estimate(key) -> number|nil` (EWMA seconds, `nil` until a sample exists)
  - `QueryStats:top(n) -> { { key = string, avg = number, max = number, samples = number }, ... }`
  - `QueryStats:warnOnce(key, message, logger) -> boolean` (used by Task 10)
  - `db.stats` on the instance, `Scheduler.stats` pointing at the same object
  - `Scheduler:requeueFront(task)`

- [ ] **Step 1: Write the failing test**

Append to the end of `tests/spectrumdb_spec.lua`:

```lua
--------------------------------------------------------------------------------
-- QUERY COST TRACKING
--------------------------------------------------------------------------------
describe("Query cost tracking", function()
    it("fingerprints statements down to their shape", function()
        local QueryStats = include("spectrumdb/query_stats.lua")
        assert_eq(
            QueryStats.fingerprint("SELECT * FROM User WHERE id = 42"),
            QueryStats.fingerprint("SELECT * FROM User WHERE id = 7"),
            "Statements differing only by a literal number must share a fingerprint")
        assert_eq(
            QueryStats.fingerprint("SELECT * FROM User WHERE name = 'bob'"),
            QueryStats.fingerprint("SELECT * FROM User WHERE name = 'alice'"),
            "Statements differing only by a string literal must share a fingerprint")
        assert_true(
            QueryStats.fingerprint("SELECT * FROM User") ~= QueryStats.fingerprint("SELECT * FROM Item"),
            "Different tables must not collide")
    end)

    it("averages observed durations", function()
        local QueryStats = include("spectrumdb/query_stats.lua")
        local stats = QueryStats.new({})
        assert_true(stats:estimate("nothing") == nil, "An unseen statement has no estimate")

        stats:record("k", 0.010)
        stats:record("k", 0.010)
        local estimate = stats:estimate("k")
        assert_true(estimate > 0.005 and estimate < 0.015, "Estimate should sit near the observed 10ms, got " .. tostring(estimate))
    end)

    it("bounds the fingerprint memo", function()
        local QueryStats = include("spectrumdb/query_stats.lua")
        local stats = QueryStats.new({ MaxFingerprints = 4 })
        for i = 1, 50 do
            stats:keyFor("SELECT " .. i .. " FROM Uniq" .. i)
        end
        assert_true(stats.fingerprintCount <= 4, "The memo must not grow without bound")
    end)
end)

--------------------------------------------------------------------------------
-- PREDICTIVE TICK BUDGETING
--------------------------------------------------------------------------------
describe("Predictive tick budgeting", function()
    it("holds back a task whose known cost would blow the remaining budget", function()
        sql.ClearMock()
        local db = initTestDBWith({ MaxExecutionTimePerTick = 0.005 })

        local heavySql = "SELECT * FROM Heavy"
        db.scheduler.stats:record(db.scheduler.stats:keyFor(heavySql), 0.040)

        local ran = {}
        db:rawQuery("SELECT * FROM Cheap", {}, 1, function() table.insert(ran, "cheap") end)
        db:rawQuery(heavySql, {}, 1, function() table.insert(ran, "heavy") end)

        timer.RunPending()
        assert_eq(#ran, 1, "Only the cheap query should have run in the first tick")
        assert_eq(ran[1], "cheap", "The cheap query runs first")

        timer.RunPending()
        assert_eq(#ran, 2, "The heavy query gets the next tick to itself")
        assert_eq(ran[2], "heavy", "The heavy query is not dropped, only deferred")
    end)

    it("never starves a heavy query when it is first in the tick", function()
        sql.ClearMock()
        local db = initTestDBWith({ MaxExecutionTimePerTick = 0.005 })

        local heavySql = "SELECT * FROM AlwaysHeavy"
        db.scheduler.stats:record(db.scheduler.stats:keyFor(heavySql), 10.0)

        local ran = false
        db:rawQuery(heavySql, {}, 1, function() ran = true end)
        timer.RunPending()

        assert_true(ran, "A task larger than the whole budget must still run, alone")
    end)

    it("records the duration of every executed query", function()
        sql.ClearMock()
        local db = initTestDBWith({})
        db:rawQuery("SELECT * FROM Recorded", {}, 1)
        timer.RunPending()

        local key = db.scheduler.stats:keyFor("SELECT * FROM Recorded")
        assert_true(db.scheduler.stats:estimate(key) ~= nil, "Executing a query must record its cost")
    end)
end)
```

- [ ] **Step 2: Run the test and verify it fails**

Run from `tests/`: `bun run_tests.ts`
Expected: FAIL — `File not found: .../lua/spectrumdb/query_stats.lua`.

- [ ] **Step 3: Create `lua/spectrumdb/query_stats.lua`**

```lua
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
```

- [ ] **Step 4: Wire it into the instance and the scheduler**

In `lua/spectrumdb/database.lua`, add the include next to the others:

```lua
local QueryStats = include("spectrumdb/query_stats.lua") or require("spectrumdb.query_stats")
```

and instantiate it in `SpectrumDB.new` **before** the scheduler is created:

```lua
    instance.stats = QueryStats.new(instance.config)
```

In `lua/spectrumdb/scheduler.lua`, point the scheduler at it in `Scheduler.new`:

```lua
    instance.stats = db.stats
```

Add the requeue helper next to `mergeDeferredQueue`:

```lua
-- Push a task back to the front of its own queue so it keeps its place in FIFO
-- order when it gets the next tick.
function Scheduler:requeueFront(task)
    task.processed = false
    local q = self.queues[task.priority]
    q.head = q.head - 1
    q.items[q.head] = task
end
```

In `processQueue`, count executions and consult the estimate before dispatch.
Immediately after `local task = self:dequeueTask()` / `if not task then break end`,
insert:

```lua
        -- Predictive budgeting. The old check ran *after* the query returned,
        -- so one 40ms statement overshot the whole budget before anything
        -- noticed (audit, complaint a). If we already know this statement is
        -- expensive, give it a fresh tick instead of stacking it on top of what
        -- we have already spent. `executed > 0` guarantees a statement larger
        -- than the entire budget still runs -- alone -- rather than starving.
        task.statsKey = task.statsKey or self.stats:keyFor(task.sql)
        local estimate = self.stats:estimate(task.statsKey)
        if estimate and executed > 0 and (SysTime() - startTime) + estimate > budget then
            self:requeueFront(task)
            break
        end
        executed = executed + 1
```

Declare `local executed = 0` next to `local startTime = SysTime()`, and record
the observed duration in both driver callbacks, right after each existing
`local duration = SysTime() - queryStartTime` line:

```lua
            self.stats:record(task.statsKey, duration)
```

- [ ] **Step 5: Run the tests and verify they pass**

Run from `tests/`: `bun run_tests.ts`
Expected: PASS.

- [ ] **Step 6: Commit**

```bash
git add lua/spectrumdb/query_stats.lua lua/spectrumdb/database.lua lua/spectrumdb/scheduler.lua tests/spectrumdb_spec.lua && git commit -m "perf: learn per-statement cost and check the tick budget before dispatch, not after"
```

---

### Task 10: Warn about the query shapes that actually block

Cost tracking gives us the data; this turns it into advice the server owner can
act on, exactly once per statement shape.

**Files:**
- Modify: `lua/spectrumdb/scheduler.lua:182-186` (the slow-query warning)
- Modify: `lua/spectrumdb/model.lua` (`findMany`, `findUnique`: warn on `contains`)
- Test: `tests/spectrumdb_spec.lua` (append a new suite at end of file)

**Interfaces:**
- Consumes: `QueryStats:warnOnce`, `QueryStats:keyFor` (Task 9); `config.logger` custom logger hook (`logging.lua:16`).
- Produces: no new API; warning text is asserted by tests.

- [ ] **Step 1: Write the failing test**

Append to the end of `tests/spectrumdb_spec.lua`:

```lua
--------------------------------------------------------------------------------
-- HEAVY QUERY WARNINGS
--------------------------------------------------------------------------------
describe("Heavy query warnings", function()
    local function collectingDB()
        local warnings = {}
        local db = initTestDBWith({
            logger = {
                warn = function(msg) table.insert(warnings, msg) end,
                info = function() end,
                error = function() end
            }
        })
        return db, warnings
    end

    local function defineScanModel(db)
        local M = db:defineModel("Scan", {
            version = 1,
            schema = {
                id = { type = db.Types.INTEGER, primaryKey = true, autoIncrement = true },
                name = { type = db.Types.STRING }
            },
            migrations = {
                [1] = function(db_mgr)
                    db_mgr:exec("CREATE TABLE Scan (id INTEGER PRIMARY KEY AUTOINCREMENT, name TEXT)")
                end
            }
        })
        timer.RunPending()
        return M
    end

    local function foundWarning(warnings, needle)
        for _, w in ipairs(warnings) do
            if string.find(w, needle, 1, true) then return true end
        end
        return false
    end

    it("warns once about a leading-wildcard LIKE", function()
        sql.ClearMock()
        local db, warnings = collectingDB()
        local Scan = defineScanModel(db)

        Scan:findMany({ where = { name = { contains = "abc" } } })
        timer.RunPending()
        Scan:findMany({ where = { name = { contains = "def" } } })
        timer.RunPending()

        assert_true(foundWarning(warnings, "cannot use an index"), "A contains filter must be flagged as a full scan")

        local count = 0
        for _, w in ipairs(warnings) do
            if string.find(w, "cannot use an index", 1, true) then count = count + 1 end
        end
        assert_eq(count, 1, "The same advice must not be repeated for every call")
    end)

    it("attaches advice to a slow query the first time it is seen", function()
        sql.ClearMock()
        local db, warnings = collectingDB()
        db.config.SlowQueryThreshold = 0

        db:rawQuery("SELECT * FROM Slow", {}, 1)
        timer.RunPending()

        assert_true(foundWarning(warnings, "Slow query detected"), "Slow queries must still be logged")
        assert_true(foundWarning(warnings, "Model:findEach"), "The advice must point at the chunked read API")
    end)
end)
```

- [ ] **Step 2: Run the test and verify it fails**

Run from `tests/`: `bun run_tests.ts`
Expected: FAIL — `A contains filter must be flagged as a full scan`.

- [ ] **Step 3: Warn on `contains`**

In `lua/spectrumdb/model.lua`, add this helper next to `taskMeta` (added in
Task 5):

```lua
-- `contains` compiles to LIKE '%value%'. No SQL engine can use an index for a
-- leading wildcard, so this is a full table scan -- on SQLite that means the
-- main thread is blocked for its whole duration (audit, complaint a).
local function warnOnUnindexableFilters(model, where)
    if not where then return end

    for field, filter in pairs(where) do
        if type(filter) == "table" and filter.contains ~= nil then
            model.db.stats:warnOnce(
                "contains:" .. model.name .. "." .. field,
                string.format(
                    "%s.%s uses `contains`, which compiles to LIKE '%%...%%' and cannot use an index. On large tables prefer an exact match, a prefix search, or Model:findEach.",
                    model.name, field),
                model.db.logger)
        end
    end
end
```

Call it at the top of `Model:findMany` (after `args = args or {}`) and at the
top of `Model:findUnique`:

```lua
    warnOnUnindexableFilters(self, args.where)
```

- [ ] **Step 4: Extend the slow-query warning with advice**

In `lua/spectrumdb/scheduler.lua`, replace the slow-query block inside the
success callback with:

```lua
            local slowThreshold = self.db.config.SlowQueryThreshold or 0.05
            if duration > slowThreshold then
                self.db.logger:warn(string.format("Slow query detected (%.2fms): %s", duration * 1000, task.sql))
                self.stats:warnOnce(
                    "advice:" .. tostring(task.statsKey),
                    string.format(
                        "The statement above blocks the main thread for its whole duration on SQLite. Add an index on its filtered columns, or read it in chunks with Model:findEach. Statement shape: %s",
                        tostring(task.statsKey)),
                    self.db.logger)
            end
```

- [ ] **Step 5: Run the tests and verify they pass**

Run from `tests/`: `bun run_tests.ts`
Expected: PASS.

- [ ] **Step 6: Commit**

```bash
git add lua/spectrumdb/model.lua lua/spectrumdb/scheduler.lua tests/spectrumdb_spec.lua && git commit -m "feat: warn once per statement shape about unindexable filters and main-thread stalls"
```

---

### Task 11: `Model:findEach` — chunked reads

The real answer to "one big SELECT blocks the thread". Keyset pagination, one
bounded chunk per tick, at low priority.

**Files:**
- Modify: `lua/spectrumdb/model.lua` (add `Model:findEach` after `Model:findMany`)
- Modify: `wiki/Client-Queries.md`
- Test: `tests/spectrumdb_spec.lua` (append a new suite at end of file)

**Interfaces:**
- Consumes: `Model:findMany` (`where`, `select`, `orderBy`, `limit`, `priority`, `cache` args), `config.ChunkSize`.
- Produces:
  - `Model:findEach(args, onChunk, onDone, onError)`
  - `args = { where = table|nil, select = table|nil, chunkSize = number|nil, priority = number|nil }`
  - `onChunk(instances)` — called once per chunk with an array of model instances
  - `onDone(totalRows)` — called once, with the number of rows visited
  - errors with `SPECTRUM_VALIDATION_ERROR` if `args.where` filters the primary key

- [ ] **Step 1: Write the failing test**

Append to the end of `tests/spectrumdb_spec.lua`:

```lua
--------------------------------------------------------------------------------
-- CHUNKED READS
--------------------------------------------------------------------------------
describe("Chunked reads (findEach)", function()
    -- The mock SQL engine ignores LIMIT and cannot evaluate `id > ?`, so this
    -- suite stubs the driver with a pager that honours both.
    local function stubPagedDriver(db, totalRows)
        db.driver.execute = function(_, query_str, bindings, onSuccess, onError, opts)
            local after = 0
            if bindings and bindings[1] then after = tonumber(bindings[1].value) or 0 end

            local limit = totalRows
            local declared = string.match(query_str, "LIMIT%s+(%d+)")
            if declared then limit = tonumber(declared) end

            local rows = {}
            for id = after + 1, math.min(totalRows, after + limit) do
                table.insert(rows, { id = tostring(id), name = "row" .. id })
            end
            onSuccess(rows, {})
        end
    end

    local function definePagedModel(db)
        local M = db:defineModel("Paged", {
            version = 1,
            schema = {
                id = { type = db.Types.INTEGER, primaryKey = true, autoIncrement = true },
                name = { type = db.Types.STRING }
            },
            migrations = {
                [1] = function(db_mgr)
                    db_mgr:exec("CREATE TABLE Paged (id INTEGER PRIMARY KEY AUTOINCREMENT, name TEXT)")
                end
            }
        })
        timer.RunPending()
        return M
    end

    it("visits every row in bounded chunks", function()
        sql.ClearMock()
        local db = initTestDB()
        local Paged = definePagedModel(db)
        stubPagedDriver(db, 25)

        local chunks = {}
        local total = nil
        Paged:findEach({ chunkSize = 10 }, function(rows)
            table.insert(chunks, #rows)
        end, function(count)
            total = count
        end)

        for _ = 1, 10 do timer.RunPending() end

        assert_eq(total, 25, "Every row must be visited exactly once")
        assert_eq(#chunks, 3, "25 rows at 10 per chunk is three chunks")
        assert_eq(chunks[1], 10, "First chunk should be full")
        assert_eq(chunks[3], 5, "Last chunk should be the remainder")
    end)

    it("issues one chunk per tick, not all of them at once", function()
        sql.ClearMock()
        local db = initTestDB()
        local Paged = definePagedModel(db)
        stubPagedDriver(db, 25)

        local chunks = 0
        Paged:findEach({ chunkSize = 10 }, function() chunks = chunks + 1 end, function() end)

        timer.RunPending()
        assert_eq(chunks, 1, "Only the first chunk may run in the first tick")
    end)

    it("rejects a filter on the primary key it paginates with", function()
        sql.ClearMock()
        local db = initTestDB()
        local Paged = definePagedModel(db)

        local failure = nil
        Paged:findEach({ where = { id = 5 } }, function() end, function() end, function(err) failure = err end)

        assert_true(failure ~= nil, "Filtering on the pagination key must be refused")
        assert_eq(failure.code, "SPECTRUM_VALIDATION_ERROR", "Refusal must use the validation error code")
    end)
end)
```

- [ ] **Step 2: Run the test and verify it fails**

Run from `tests/`: `bun run_tests.ts`
Expected: FAIL — `attempt to call a nil value (method 'findEach')`.

- [ ] **Step 3: Implement `findEach`**

In `lua/spectrumdb/model.lua`, add immediately after `Model:findMany`:

```lua
-- Reads a whole result set in bounded chunks, one chunk per tick, using keyset
-- pagination on the primary key. Time-slicing cannot preempt a single large
-- SELECT (audit, complaint a) -- this is how you avoid issuing one at all.
--
--   Player:findEach({ chunkSize = 500 }, function(rows)
--       for _, row in ipairs(rows) do ... end
--   end, function(total) print("visited " .. total) end)
function Model:findEach(args, onChunk, onDone, onError)
    args = args or {}
    onChunk = onChunk or function() end
    onDone = onDone or function() end
    onError = onError or function(err) self.db.logger:error(err.message) end

    local pk = self.pk_col
    if args.where and args.where[pk] ~= nil then
        onError({
            code = "SPECTRUM_VALIDATION_ERROR",
            field = pk,
            message = "findEach paginates on the primary key and cannot also filter on it. Use findMany for that."
        })
        return
    end

    local chunkSize = math.floor(tonumber(args.chunkSize) or tonumber(self.db.config.ChunkSize) or 200)
    if chunkSize < 1 then chunkSize = 1 end

    local cursor = nil
    local visited = 0

    local function nextChunk()
        local where = {}
        for k, v in pairs(args.where or {}) do where[k] = v end
        if cursor ~= nil then
            where[pk] = { gt = cursor }
        end

        self:findMany({
            where = where,
            select = args.select,
            orderBy = { [pk] = "ASC" },
            limit = chunkSize,
            -- Low priority by default: a background scan must yield to the
            -- gameplay queries it shares the budget with.
            priority = args.priority or 2,
            -- A scan would evict every useful entry from a bounded cache, and
            -- its chunks are never repeated anyway.
            cache = false
        }, function(rows)
            local n = #rows
            visited = visited + n

            if n > 0 then
                cursor = rows[n][pk]
                onChunk(rows)
            end

            if n < chunkSize then
                onDone(visited)
            elseif timer and timer.Simple then
                -- Hand the frame back before asking for the next chunk.
                timer.Simple(0, nextChunk)
            else
                nextChunk()
            end
        end, onError)
    end

    nextChunk()
end
```

- [ ] **Step 4: Run the tests and verify they pass**

Run from `tests/`: `bun run_tests.ts`
Expected: PASS.

- [ ] **Step 5: Document it**

Add to `wiki/Client-Queries.md`:

```markdown
### Reading a large table without stalling the server

`findMany` issues one statement. On SQLite that statement runs synchronously on
the main thread, and the scheduler cannot interrupt it — a scan over 50 000 rows
freezes the frame for as long as SQLite needs. `findEach` splits the same read
into bounded chunks, one per tick:

```lua
Player:findEach({ chunkSize = 500 }, function(rows)
    for _, row in ipairs(rows) do
        -- called once per chunk, on separate ticks
    end
end, function(total)
    print("visited " .. total .. " rows")
end)
```

- Pagination uses the primary key, so `where` may not filter on it.
- Chunks run at priority 2 (low) by default, so gameplay queries go first.
- Chunk results are never cached; a scan would evict everything useful.
- `chunkSize` defaults to the instance's `ChunkSize` config, itself defaulting
  to 200.
```

- [ ] **Step 6: Commit**

```bash
git add lua/spectrumdb/model.lua wiki/Client-Queries.md tests/spectrumdb_spec.lua && git commit -m "feat: add Model:findEach for chunked, tick-yielding reads of large tables"
```

---

# Phase 4 — Overhead and honesty (complaints e and f)

### Task 12: Benchmark harness

Complaint (f) is correct and the trade is deliberate — but "slower for one
isolated query" has to become a number before we can publish guidance about it.
This task builds the measurement; Task 13 acts on it.

**Files:**
- Create: `tests/bench.lua`
- Create: `tests/run_bench.ts`
- Modify: `tests/package.json` (add a `bench` script)

**Interfaces:**
- Consumes: `SpectrumDB.new`, `db:defineModel`, `Model:findUnique`, `Model:create`.
- Produces: `bun run_bench.ts` printing `raw`, `spectrumdb` and `overhead` figures in microseconds per query.

- [ ] **Step 1: Create the benchmark body**

Create `tests/bench.lua`:

```lua
-- Minimal Garry's Mod surface. Unlike spectrumdb_spec.lua's mock, this one does
-- as little as possible: we are measuring SpectrumDB's own orchestration cost,
-- so the "database" must not contribute any of its own.
function SysTime() return os.clock() end

local pendingTimers = {}
timer = {
    Simple = function(_, callback) table.insert(pendingTimers, callback) end
}

local function drainTimers()
    while #pendingTimers > 0 do
        local run = pendingTimers
        pendingTimers = {}
        for _, callback in ipairs(run) do callback() end
    end
end

sql = {
    Query = function() return nil end,
    QueryValue = function() return nil end,
    LastError = function() return nil end,
    SQLStr = function(str) return "'" .. tostring(str) .. "'" end
}

function include(path)
    local content = readProjectFile("lua/" .. path)
    local fn, err = load(content, "lua/" .. path)
    if not fn then error("Failed to load " .. path .. ": " .. tostring(err)) end
    return fn()
end

local dbLib = include("spectrumdb/database.lua")
dbLib.Drivers = dbLib.Drivers or {}
dbLib.Drivers.SQLite = include("spectrumdb/driver_sqlite.lua")

local db = dbLib.new({ driver = "sqlite" })
local Bench = db:defineModel("Bench", {
    version = 1,
    schema = {
        id = { type = db.Types.INTEGER, primaryKey = true, autoIncrement = true },
        name = { type = db.Types.STRING }
    },
    migrations = {
        [1] = function(db_mgr) db_mgr:exec("CREATE TABLE Bench (id INTEGER PRIMARY KEY AUTOINCREMENT, name TEXT)") end
    }
})
drainTimers()

local ITERATIONS = 20000

local rawStart = os.clock()
for i = 1, ITERATIONS do
    sql.Query("SELECT id, name FROM Bench WHERE id = " .. i .. " LIMIT 1")
end
local rawSeconds = os.clock() - rawStart

local spectrumStart = os.clock()
for i = 1, ITERATIONS do
    Bench:findUnique({ where = { id = i }, cache = false })
end
drainTimers()
local spectrumSeconds = os.clock() - spectrumStart

local rawMicros = rawSeconds / ITERATIONS * 1e6
local spectrumMicros = spectrumSeconds / ITERATIONS * 1e6

print(string.format("iterations        : %d", ITERATIONS))
print(string.format("raw sql.Query     : %.2f us/query", rawMicros))
print(string.format("spectrumdb        : %.2f us/query", spectrumMicros))
print(string.format("overhead          : %.2f us/query (%.1fx)", spectrumMicros - rawMicros, spectrumMicros / math.max(rawMicros, 0.0001)))
```

- [ ] **Step 2: Create the harness entrypoint**

Create `tests/run_bench.ts`:

```typescript
import { LuaFactory } from "wasmoon";
import * as fs from "fs";
import * as path from "path";

async function main() {
  const factory = new LuaFactory();
  const lua = await factory.createEngine();

  lua.global.set("print", (...args: any[]) => {
    console.log(...args.map(arg => (typeof arg === "object" ? JSON.stringify(arg) : String(arg))));
  });

  lua.global.set("readProjectFile", (relativePath: string) => {
    const fullPath = path.resolve(process.cwd(), "..", relativePath);
    if (!fs.existsSync(fullPath)) {
      throw new Error(`File not found: ${fullPath}`);
    }
    return fs.readFileSync(fullPath, "utf-8");
  });

  console.log("SpectrumDB overhead benchmark");
  const benchPath = path.resolve(process.cwd(), "bench.lua");
  await lua.doString(fs.readFileSync(benchPath, "utf-8"));
  process.exit(0);
}

main().catch(err => {
  console.error("Benchmark failed:", err);
  process.exit(1);
});
```

- [ ] **Step 3: Add the npm script**

In `tests/package.json`, add to `scripts`:

```json
    "bench": "tsx run_bench.ts"
```

- [ ] **Step 4: Run the benchmark and record the baseline**

Run from `tests/`: `bun run_bench.ts`
Expected: four lines of output ending in `overhead : <N> us/query (<M>x)`.
Write the numbers down — Task 13 has to beat them, and Task 14 publishes them.

- [ ] **Step 5: Commit**

```bash
git add tests/bench.lua tests/run_bench.ts tests/package.json && git commit -m "test: add a benchmark measuring SpectrumDB's per-query overhead against raw sql.Query"
```

---

### Task 13: Trim the hot path

Three avoidable costs on the per-query path, now measurable.

**Files:**
- Modify: `lua/spectrumdb/model.lua:423-433` and `:498-507` (cache key construction)
- Modify: `lua/spectrumdb/scheduler.lua:52-63` (per-tick closure allocation)
- Test: `tests/spectrumdb_spec.lua` (append a new suite at end of file)

**Interfaces:**
- Consumes: `Cache:buildKey` (Task 1).
- Produces: `Model._buildCacheKeyData(sql_str, bindings, include) -> string` (exported on the `Model` table for testing), `Scheduler._tickFn`.

- [ ] **Step 1: Write the failing test**

Append to the end of `tests/spectrumdb_spec.lua`:

```lua
--------------------------------------------------------------------------------
-- CACHE KEY CONSTRUCTION
--------------------------------------------------------------------------------
describe("Cache key construction", function()
    local Model = include("spectrumdb/model.lua")

    it("serializes bindings in order", function()
        local key = Model._buildCacheKeyData("SELECT * FROM T WHERE a = ? AND b = ?", {
            { value = 5 }, { value = "x" }
        }, nil)
        assert_eq(key, "SELECT * FROM T WHERE a = ? AND b = ?:5:x", "Bindings must append in order")
    end)

    it("is stable regardless of include iteration order", function()
        local first = Model._buildCacheKeyData("SELECT 1", nil, { alpha = true, beta = true })
        local second = Model._buildCacheKeyData("SELECT 1", nil, { beta = true, alpha = true })
        assert_eq(first, second, "Include keys must be sorted so the same query maps to the same cache key")
    end)

    it("handles the no-bindings, no-include case", function()
        assert_eq(Model._buildCacheKeyData("SELECT 1", nil, nil), "SELECT 1", "A bare statement is its own key data")
    end)
end)
```

- [ ] **Step 2: Run the test and verify it fails**

Run from `tests/`: `bun run_tests.ts`
Expected: FAIL — `attempt to call a nil value (field '_buildCacheKeyData')`.

- [ ] **Step 3: Replace the concatenation loops**

In `lua/spectrumdb/model.lua`, add near `taskMeta`:

```lua
-- Cache key data used to be built with `..` inside a loop, allocating a new
-- string per binding (audit, complaint f). One table.concat allocates once.
-- Include names are sorted because pairs() order is not stable, and an unstable
-- cache key is a cache miss wearing a disguise.
function Model._buildCacheKeyData(sql_str, bindings, include)
    local parts = { sql_str }

    if bindings then
        for i = 1, #bindings do
            parts[#parts + 1] = ":"
            parts[#parts + 1] = tostring(bindings[i].value)
        end
    end

    if include then
        local names = {}
        for name in pairs(include) do names[#names + 1] = name end
        table.sort(names)
        for i = 1, #names do
            parts[#parts + 1] = "+inc:"
            parts[#parts + 1] = names[i]
        end
    end

    return table.concat(parts)
end
```

In `Model:findUnique`, replace the whole "Serialize intent for cache" block
(lines ~423-431) with:

```lua
    local cacheKeyData = Model._buildCacheKeyData(sql_str, bindings, args.include)
```

Do the same in `Model:findMany` (lines ~498-505).

- [ ] **Step 4: Reuse the per-tick closure**

In `lua/spectrumdb/scheduler.lua`, change `scheduleTick` to allocate its
callback once per scheduler rather than once per tick:

```lua
function Scheduler:scheduleTick()
    if self.paused then return end
    if not self.scheduled and not self.running then
        self.scheduled = true
        if timer and timer.Simple then
            if not self._tickFn then
                self._tickFn = function() self:processQueue() end
            end
            timer.Simple(0, self._tickFn)
        else
            -- Fallback if no timer (e.g. tests without mock)
            self:processQueue()
        end
    end
end
```

- [ ] **Step 5: Run the tests and the benchmark**

Run from `tests/`: `bun run_tests.ts`
Expected: PASS.

Run from `tests/`: `bun run_bench.ts`
Expected: `overhead` at or below the figure recorded in Task 12 Step 4. Record
the new number; Task 14 publishes it.

- [ ] **Step 6: Commit**

Include both benchmark figures in the commit message:

```bash
git add lua/spectrumdb/model.lua lua/spectrumdb/scheduler.lua tests/spectrumdb_spec.lua && git commit -m "perf: build cache keys with table.concat and stop allocating a closure per tick"
```

---

### Task 14: Capability API and honest documentation

Every remaining item is a claim the code does not honour. Fix the claims, expose
the truth as data, and lock it behind a test.

**Files:**
- Modify: `lua/spectrumdb/database.lua` (add `SpectrumDB:capabilities()`)
- Modify: `lua/spectrumdb/driver_tmysql4.lua:105-171` (guard the `Prepare` path, set the flag to the verified truth)
- Modify: `README.md:12`, `:16`
- Modify: `wiki/Concepts-Execution-Engine.md:33`, `wiki/Addon-Integration-Guide.md:96`, `wiki/Client-Queries.md:128`
- Modify: `wiki/log.md` (append a new entry; do not rewrite past entries)
- Test: `tests/spectrumdb_spec.lua` (append a new suite at end of file)

**Interfaces:**
- Consumes: `Driver.capabilities` (Task 6), the benchmark figure from Task 13.
- Produces: `db:capabilities() -> { nativePrepared, concurrentSessions, blocksMainThread }`.

- [ ] **Step 1: Write the failing test**

Append to the end of `tests/spectrumdb_spec.lua`:

```lua
--------------------------------------------------------------------------------
-- DOCUMENTED CLAIMS
--------------------------------------------------------------------------------
describe("Documented claims", function()
    local function readDoc(relativePath)
        return readProjectFile(relativePath)
    end

    it("exposes driver capabilities as data", function()
        local db = initTestDB()
        local caps = db:capabilities()
        assert_true(caps ~= nil, "capabilities() must return a table")
        assert_false(caps.nativePrepared, "The SQLite driver has no prepare API")
        assert_true(caps.blocksMainThread, "The SQLite driver runs on the main thread")
    end)

    it("no longer promises the server can never freeze", function()
        for _, doc in ipairs({ "README.md", "wiki/Concepts-Execution-Engine.md", "wiki/Addon-Integration-Guide.md" }) do
            local text = string.lower(readDoc(doc))
            assert_true(string.find(text, "never freeze", 1, true) == nil, doc .. " still claims the server can never freeze")
            assert_true(string.find(text, "never drop frames", 1, true) == nil, doc .. " still claims frames are never dropped")
        end
    end)

    it("no longer claims native prepared statements for every driver", function()
        local readme = readDoc("README.md")
        assert_true(string.find(readme, "Native Prepared Statements (`database:prepare()`)", 1, true) == nil,
            "README still makes the blanket prepared-statement claim")
        assert_true(string.find(readme, "nativePrepared", 1, true) ~= nil,
            "README must document the per-driver capability flags")
    end)

    it("publishes the measured per-query overhead", function()
        local readme = readDoc("README.md")
        assert_true(string.find(readme, "us/query", 1, true) ~= nil,
            "README must state the measured overhead, not just describe it")
    end)
end)
```

- [ ] **Step 2: Run the test and verify it fails**

Run from `tests/`: `bun run_tests.ts`
Expected: FAIL — `attempt to call a nil value (method 'capabilities')`.

- [ ] **Step 3: Expose the capability API**

In `lua/spectrumdb/database.lua`, add after `SpectrumDB:getModel`:

```lua
-- What the active driver can actually do. Documentation and addons should ask
-- this rather than assume; the answers differ per driver (see README).
function SpectrumDB:capabilities()
    return self.driver.capabilities or {
        nativePrepared = false,
        concurrentSessions = false,
        blocksMainThread = true
    }
end
```

- [ ] **Step 4: Make the tmysql4 prepare claim true or make it false**

`driver_tmysql4.lua:111` calls `conn:Prepare(query_str)`. Verify against the
tmysql4 build the server actually loads (check the module's own documentation,
or `PrintTable(getmetatable(conn))` on a live server) whether `Prepare` exists.

- If it exists: set `nativePrepared = true` in that driver's `capabilities`
  table and leave the code path as-is.
- If it does not (the likely case — it is not part of tmysql4's documented
  surface): keep `nativePrepared = false` and make the driver fall back instead
  of erroring. Replace the `local stmt = conn:Prepare(query_str)` guard with:

```lua
    if bindings and #bindings > 0 and conn.Prepare then
        local stmt = conn:Prepare(query_str)
        if not stmt then
            onError({
                code = "SPECTRUM_SQL_ERROR",
                message = "Failed to prepare statement",
                sql = query_str
            })
            return
        end
```

and add an interpolating branch before the final `conn:Query(query_str, ...)`:

```lua
    elseif bindings and #bindings > 0 then
        -- This build of tmysql4 has no Prepare. Fall back to server-side
        -- escaping via conn:Escape (see TMySQL4Driver:escape) -- injection-safe,
        -- but not a prepared statement, and capabilities.nativePrepared says so.
        local index = 0
        local escapeErr = nil
        local finalSql = string.gsub(query_str, "%?", function()
            index = index + 1
            local binding = bindings[index]
            if not binding then return "NULL" end
            local escaped, err = self:escape(binding.value, binding.type)
            if err then escapeErr = err return "NULL" end
            return escaped
        end)

        if escapeErr then onError(escapeErr) return end
        conn:Query(finalSql, onQueryCompleted)
    else
```

- [ ] **Step 5: Rewrite the false claims**

In `README.md`, replace the time-slicing bullet (line 12) with:

```markdown
- **Time-Sliced Scheduler**: Queries are queued and dispatched under a `SysTime()` budget (default 5 ms per tick, `MaxExecutionTimePerTick`). A burst of 500 queries is spread across ticks instead of running in one frame, and a statement whose measured cost would not fit in what is left of the tick is held back for the next one. What this cannot do: interrupt a query that is already running. On SQLite, `sql.Query` is synchronous and uninterruptible, so a single slow statement blocks the main thread for its whole duration — use `Model:findEach` for large reads, and index what you filter on. On MySQL (mysqloo/tmysql4) queries run off-thread on a connection pool and do not block the frame at all.
```

Replace the parameter-binding bullet (line 16) with:

```markdown
- **Strict Parameter Binding**: Every value is type-checked against your schema and escaped or bound by the driver — SQL injection is not reachable through the query builder on any driver. How that binding happens differs, and `db:capabilities()` reports it: `nativePrepared = true` on mysqloo, where values are sent as real prepared-statement parameters; `nativePrepared = false` on SQLite, where GLua's `sql` library exposes no prepare API and values are escaped with `sql.SQLStr` and interpolated. Same safety guarantee, different mechanism — see [Concepts: Execution Engine](wiki/Concepts-Execution-Engine.md).
```

Add a new section near the bottom of `README.md`:

```markdown
## Overhead, honestly

SpectrumDB is a queue, a cache and a query builder in front of your database. It
is not free. Measured with `bun run_bench.ts` in `tests/`:

| Path | Cost |
| --- | --- |
| Raw `sql.Query` | *(fill in from the benchmark)* us/query |
| Through SpectrumDB | *(fill in from the benchmark)* us/query |

That overhead buys burst absorption, in-flight deduplication, result caching,
typed validation and transactions. It is a bad trade for an addon that runs one
query every ten seconds — call `sql.Query` directly there. It is a good trade
for anything that reads or writes on player events, on a timer, or in bulk.
```

Replace the shared-budget claim in `wiki/Addon-Integration-Guide.md` (line 96)
with:

```markdown
4. **Shared Tick Budget**: All addons share one 5 ms tick budget, so 100 installed addons cannot each burn a frame's worth of queries. The budget bounds how much work is *started* per tick; it cannot shorten a query already running, so on SQLite one badly indexed statement still blocks the frame no matter how many addons are installed.
```

Replace the tick-budgeting bullet in `wiki/Concepts-Execution-Engine.md`
(line 33) with:

```markdown
- **Tick Budgeting**: The Scheduler dispatches database tasks for up to **5 milliseconds** per tick (`MaxExecutionTimePerTick`). If the queue is larger than that, the remainder moves to the next frame. Before starting a task the Scheduler compares its measured average cost against the time left in the tick and defers it if it will not fit, so the worst overshoot is one query rather than a whole backlog. A statement that alone exceeds the budget still runs — deferring it forever would be worse — so on SQLite, where `sql.Query` is synchronous, a slow statement blocks the main thread for its full duration. Use `Model:findEach` for large reads.
```

Fix the `rawQuery` note in `wiki/Client-Queries.md` (line 128):

```markdown
> `rawQuery` escapes and binds values through the active driver, so it is safe against injection — natively prepared on mysqloo, escaped and interpolated on SQLite. It bypasses the deduplication cache entirely, and because SpectrumDB cannot know which tables a raw statement touches, it is also deferred conservatively whenever any transaction is open. Use it sparingly.
```

- [ ] **Step 6: Append the changelog entry**

Add to the top of the entries in `wiki/log.md` (leave the existing entries
untouched — they are history, not claims):

```markdown
## 2026-08-24 — Performance & honesty audit

- **Cache**: per-model key index (invalidation no longer scans the whole store), `CacheMaxEntries` bound with FIFO eviction, generation fencing so a read that raced a write cannot be cached, per-query `cache = false` opt-out.
- **Transactions**: the lock is now scoped to the tables a transaction declares, MySQL transactions are pinned to a single pool connection instead of round-robining their statements across the pool, and `TransactionTimeout` rolls back a transaction that never commits.
- **Scheduler**: per-statement cost tracking with the tick budget checked *before* dispatch, one-shot warnings for unindexable filters and main-thread stalls, and `Model:findEach` for chunked reads.
- **Docs**: the "never freeze" and blanket "native prepared statements" claims are gone; `db:capabilities()` reports what each driver actually does, and the measured per-query overhead is published in the README.
```

- [ ] **Step 7: Fill in the benchmark numbers**

Run from `tests/`: `bun run_bench.ts`, then replace both *(fill in from the
benchmark)* placeholders in `README.md` with the printed `us/query` figures.

- [ ] **Step 8: Run the tests and verify they pass**

Run from `tests/`: `bun run_tests.ts`
Expected: PASS, including the whole "Documented claims" suite.

- [ ] **Step 9: Commit**

```bash
git add lua/spectrumdb/database.lua lua/spectrumdb/driver_tmysql4.lua README.md wiki/ tests/spectrumdb_spec.lua && git commit -m "docs: replace the never-freeze and prepared-statement claims with per-driver capabilities and measured overhead"
```

---

## Verification checklist

After Task 14, all of the following must hold:

- [ ] `bun run_tests.ts` in `tests/` prints `All tests passed successfully!` and exits 0.
- [ ] `bun run_bench.ts` in `tests/` prints an overhead figure no worse than the Task 12 baseline.
- [ ] `git log --oneline` shows one commit per task, in order.
- [ ] `grep -ri "never freeze" README.md wiki/` returns only `wiki/log.md` (historical entries).
- [ ] `grep -r "fill in from the benchmark" README.md` returns nothing — both figures replaced with real numbers in Task 14 Step 7.
- [ ] Complaint coverage: (a) Tasks 9, 10, 11, 14 · (b) Tasks 5, 6, 7, 8, 8b · (c) Tasks 1, 2 · (d) Tasks 3, 4 · (e) Tasks 6, 14 · (f) Tasks 5, 12, 13, 14.
- [ ] Decisions coverage: item 1 → Task 8 Steps 1/5 · item 2 → Task 8 Step 3 · item 3 → Task 8b · item 4 → process (checkpoint after Tasks 4, 8b, 11, 14).

