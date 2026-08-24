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
