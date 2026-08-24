local SpectrumDB = {}
SpectrumDB.__index = SpectrumDB

SpectrumDB.Drivers = {}

SpectrumDB.Types = {
    STRING    = "STRING",
    INTEGER   = "INTEGER",
    FLOAT     = "FLOAT",
    BOOLEAN   = "BOOLEAN",
    JSON      = "JSON",
    DATETIME  = "DATETIME",
    VECTOR    = "VECTOR",
    ANGLE     = "ANGLE"
}

-- Includes
local Logger = include("spectrumdb/logging.lua") or require("spectrumdb.logging")
local TransactionCoordinator = include("spectrumdb/transaction.lua") or require("spectrumdb.transaction")
local Model = include("spectrumdb/model.lua") or require("spectrumdb.model")
local Migrator = include("spectrumdb/migrator.lua") or require("spectrumdb.migrator")
local Scheduler = include("spectrumdb/scheduler.lua") or require("spectrumdb.scheduler")
local Cache = include("spectrumdb/cache.lua") or require("spectrumdb.cache")
local QueryStats = include("spectrumdb/query_stats.lua") or require("spectrumdb.query_stats")

SpectrumDB._instances = {}

function SpectrumDB.register(name, dbInstance)
    SpectrumDB._instances[name] = dbInstance
end

function SpectrumDB.get(name)
    return SpectrumDB._instances[name]
end

function SpectrumDB.new(config)
    local instance = setmetatable({}, SpectrumDB)
    instance.config = config or {}
    
    -- Instantiate Logger
    instance.logger = Logger.new(instance.config)
    
    -- Model Registry
    instance.models = {}
    instance._pendingModels = {}
    instance._ready = false
    
    -- Instantiate Transaction Coordinator
    instance.txCoordinator = TransactionCoordinator.new(instance)
    
    -- Per-statement cost history, consulted by the scheduler before it starts a
    -- query and by the warnings in model.lua. Must exist before the scheduler.
    instance.stats = QueryStats.new(instance.config)

    -- Instantiate Gateway (Scheduler & Cache)
    instance.scheduler = Scheduler.new(instance)
    instance.cache = Cache.new(instance)
    
    -- Instantiate Driver
    local driverName = string.lower(instance.config.driver or "sqlite")
    if driverName == "mysqloo" and SpectrumDB.Drivers.MySQLOO then
        instance.driver = SpectrumDB.Drivers.MySQLOO.new(instance, SpectrumDB.Drivers)
    elseif driverName == "tmysql4" and SpectrumDB.Drivers.TMySQL4 then
        instance.driver = SpectrumDB.Drivers.TMySQL4.new(instance, SpectrumDB.Drivers)
    else
        if not SpectrumDB.Drivers.SQLite then
            error("SQLite driver not found!")
        end
        instance.driver = SpectrumDB.Drivers.SQLite.new(instance)
    end
    
    -- Connect Driver
    if instance.driver.connect then
        instance.driver:connect(instance.config, function()
            instance._ready = true
            instance.logger:info("Database connected successfully.")
            if Migrator and Migrator.runAll then
                Migrator.runAll(instance, instance._pendingModels)
            end
        end, function(err)
            instance.logger:error("Database connection failed", err.message or tostring(err))
        end)
    end
    
    return instance
end

function SpectrumDB:transaction(optsOrFunc, funcOrOnSuccess, onSuccessOrOnError, maybeOnError)
    self.txCoordinator:transaction(optsOrFunc, funcOrOnSuccess, onSuccessOrOnError, maybeOnError)
end

function SpectrumDB:defineModel(modelName, schema)
    if self.models[modelName] then
        self.logger:warn("Model " .. modelName .. " is already defined. Overwriting.")
    end
    
    local modelInstance = Model.new(self, modelName, schema)
    self.models[modelName] = modelInstance
    
    if not self._ready then
        table.insert(self._pendingModels, modelInstance)
    else
        -- Late load migration
        if Migrator and Migrator.run then
            self.logger:info("Late-loading migration for " .. modelName)
            Migrator.run(self, modelInstance, true)
        end
    end
    
    return modelInstance
end

function SpectrumDB:getModel(modelName)
    return self.models[modelName]
end

-- What the active driver can actually do. Documentation and addons should ask
-- this rather than assume; the answers differ per driver (see README).
function SpectrumDB:capabilities()
    return self.driver.capabilities or {
        nativePrepared = false,
        concurrentSessions = false,
        blocksMainThread = true
    }
end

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

return SpectrumDB
