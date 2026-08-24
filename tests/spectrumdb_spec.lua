-- Mocks for Garry's Mod environment
function Vector(x, y, z)
    return { x = tonumber(x) or 0, y = tonumber(y) or 0, z = tonumber(z) or 0, __isVector = true }
end

function Angle(p, y, r)
    return { p = tonumber(p) or 0, y = tonumber(y) or 0, r = tonumber(r) or 0, __isAngle = true }
end

-- GLua type predicates. SpectrumDB uses these rather than raw type() checks
-- because GMod's Vector/Angle are userdata in the engine but plain tables here.
function isstring(v) return type(v) == "string" end
function isnumber(v) return type(v) == "number" end
function isbool(v) return type(v) == "boolean" end
function istable(v) return type(v) == "table" end
function isfunction(v) return type(v) == "function" end
function isvector(v) return type(v) == "table" and v.__isVector == true end
function isangle(v) return type(v) == "table" and v.__isAngle == true end
function IsValid(v) return v ~= nil and v ~= false end

function Color(r, g, b, a)
    return { r = r, g = g, b = b, a = a or 255, __isColor = true }
end

-- MsgC takes interleaved Color/string arguments; the mock drops the colours and
-- forwards the text to print(), which the Bun runner redirects to the console.
function MsgC(...)
    local out = {}
    for i = 1, select("#", ...) do
        local arg = select(i, ...)
        if not (type(arg) == "table" and arg.__isColor) then
            table.insert(out, tostring(arg))
        end
    end
    print((string.gsub(table.concat(out), "\n$", "")))
end

function Msg(...) print(...) end
function MsgN(...) print(...) end
function ErrorNoHalt(...) print("[ERROR] ", ...) end

-- util: only the two JSON helpers SpectrumDB touches. No spec currently stores a
-- JSON column, so these deliberately cover flat tables only and raise on nesting
-- rather than silently returning something the engine would not.
util = {}

function util.TableToJSON(tbl)
    local parts = {}
    local isArray = #tbl > 0
    for k, v in pairs(tbl) do
        local encoded
        if type(v) == "string" then
            encoded = '"' .. string.gsub(v, '"', '\\"') .. '"'
        elseif type(v) == "number" or type(v) == "boolean" then
            encoded = tostring(v)
        else
            error("util.TableToJSON mock: unsupported value type " .. type(v))
        end
        table.insert(parts, isArray and encoded or ('"' .. tostring(k) .. '":' .. encoded))
    end
    return isArray and ("[" .. table.concat(parts, ",") .. "]")
        or ("{" .. table.concat(parts, ",") .. "}")
end

function util.JSONToTable(str)
    local body = string.match(str, "^%s*{(.*)}%s*$")
    if not body then return nil end
    local result = {}
    for key, value in string.gmatch(body, '"([^"]+)"%s*:%s*([^,]+)') do
        value = string.match(value, "^%s*(.-)%s*$")
        local unquoted = string.match(value, '^"(.*)"$')
        if unquoted then
            result[key] = unquoted
        elseif value == "true" then
            result[key] = true
        elseif value == "false" then
            result[key] = false
        else
            result[key] = tonumber(value)
        end
    end
    return result
end

local _systime = 1000.0
function SysTime()
    _systime = _systime + 0.001
    return _systime
end

timer = {}
local pending_timers = {}
function timer.Simple(delay, callback)
    table.insert(pending_timers, { delay = delay, callback = callback })
end

function timer.RunPending()
    local ran = false
    local run = pending_timers
    pending_timers = {}
    for _, t in ipairs(run) do
        t.callback()
        ran = true
    end
    return ran
end

-- Mock GMod sql engine
sql = {}
local mock_db_tables = {}
local mock_db_rows = {}
local mock_last_error = nil      -- interrupteur : fait echouer TOUTES les requetes
local mock_error_message = nil   -- message rapporte par sql.LastError()
local mock_query_log = {}
local mock_last_insert_id = nil

function sql.ClearMock()
    mock_db_tables = {}
    mock_db_rows = {}
    mock_last_error = nil
    mock_error_message = nil
    mock_query_log = {}
    mock_last_insert_id = nil
end

function sql.QueryValue(query_str)
    if string.find(string.upper(query_str), "LAST_INSERT_ROWID") then
        return mock_last_insert_id and tostring(mock_last_insert_id) or nil
    end
    return nil
end

function sql.Query(query_str)
    print("MOCK QUERY RUN:", query_str)
    table.insert(mock_query_log, query_str)
    
    if mock_last_error then
        return false
    end
    
    query_str = string.gsub(query_str, "%s+", " ")
    query_str = string.gsub(query_str, "^%s+", "")
    query_str = string.gsub(query_str, "%s+$", "")
    
    local upper = string.upper(query_str)
    
    if string.match(upper, "^CREATE TABLE") then
        local tableName = string.match(query_str, "CREATE TABLE IF NOT EXISTS%s+([%w_]+)") or string.match(query_str, "CREATE TABLE%s+([%w_]+)")
        if tableName then
            -- Un vrai SQLite refuse un CREATE TABLE sans IF NOT EXISTS sur une
            -- table existante. Ce mock l'acceptait, ce qui a masque pendant
            -- longtemps un migrateur qui creait chaque table deux fois sur une
            -- base vierge : la seconde creation echouait en production et
            -- empechait tout modele de s'initialiser.
            local tolerant = string.find(upper, "IF NOT EXISTS", 1, true) ~= nil
            if mock_db_tables[tableName] and not tolerant then
                mock_error_message = "table " .. tableName .. " already exists"
                return false
            end

            mock_db_tables[tableName] = true
            mock_db_rows[tableName] = mock_db_rows[tableName] or {}
        end
        return nil
    elseif string.match(upper, "^INSERT") then
        local tableName, columns_str, values_str = string.match(query_str, "INSERT%s+.-INTO%s+([%w_]+)%s*%((.-)%)%s*VALUES%s*%(%s*(.-)%s*%)")
        if tableName and mock_db_rows[tableName] then
            local cols = {}
            for col in string.gmatch(columns_str, "[%w_]+") do
                table.insert(cols, col)
            end
            
            local vals = {}
            for val in string.gmatch(values_str, "[^,]+") do
                val = string.gsub(val, "^%s*['\"]", "")
                val = string.gsub(val, "['\"]%s*$", "")
                val = string.gsub(val, "^%s*", "")
                val = string.gsub(val, "%s*$", "")
                table.insert(vals, val)
            end
            
            local row = {}
            for i, col in ipairs(cols) do
                row[col] = vals[i]
            end
            
            if not row.id then
                row.id = tostring(#mock_db_rows[tableName] + 1)
            end
            mock_last_insert_id = tonumber(row.id)

            local replaced = false
            if tableName == "_spectrumdb_migrations" then
                for _, r in ipairs(mock_db_rows[tableName]) do
                    if r.model_name == row.model_name then
                        r.version = row.version
                        r.applied_at = row.applied_at
                        replaced = true
                        break
                    end
                end
            end
            
            if not replaced then
                table.insert(mock_db_rows[tableName], row)
            end
            return nil
        end
        return false
    elseif string.match(upper, "^SELECT") then
        local tableName = string.match(query_str, "FROM%s+([%w_]+)")
        if tableName and mock_db_rows[tableName] then
            if string.match(upper, "PRAGMA TABLE_INFO") then
                local pragmaTable = string.match(query_str, "PRAGMA table_info%(([%w_]+)%)")
                if pragmaTable and mock_db_tables[pragmaTable] then
                    return {
                        { cid = "0", name = "id", type = "INTEGER", notnull = "0", dflt_value = nil, pk = "1" },
                        { cid = "1", name = "steamid", type = "TEXT", notnull = "0", dflt_value = nil, pk = "0" },
                        { cid = "2", name = "points", type = "INTEGER", notnull = "0", dflt_value = "0", pk = "0" }
                    }
                end
                return nil
            end
            
            local q = string.gsub(query_str, "%s+LIMIT%s+%d+%s*$", "")
            local where_col, where_val = string.match(q, "WHERE%s+([%w_]+)%s*=%s*['\"]?(.-)['\"]?%s*$")
            if where_col then
                where_val = string.gsub(where_val, "['\"]", "")
                local results = {}
                for _, r in ipairs(mock_db_rows[tableName]) do
                    if r[where_col] == where_val then
                        table.insert(results, r)
                    end
                end
                return #results > 0 and results or nil
            end
            
            return #mock_db_rows[tableName] > 0 and mock_db_rows[tableName] or nil
        end
        return nil
    elseif string.match(upper, "^UPDATE") then
        local tableName = string.match(query_str, "UPDATE%s+([%w_]+)")
        if tableName and mock_db_rows[tableName] then
            local set_clause, where_col, where_val = string.match(query_str, "SET%s+(.-)%s+WHERE%s+([%w_]+)%s*=%s*['\"]?(.-)['\"]?%s*$")
            if set_clause and where_col then
                where_val = string.gsub(where_val, "['\"]", "")
                local updates = {}
                for part in string.gmatch(set_clause, "[^,]+") do
                    local col, val = string.match(part, "([%w_]+)%s*=%s*(.-)%s*$")
                    if col and val then
                        val = string.gsub(val, "^%s*['\"]", "")
                        val = string.gsub(val, "['\"]%s*$", "")
                        updates[col] = val
                    end
                end

                local count = 0
                for _, r in ipairs(mock_db_rows[tableName]) do
                    if r[where_col] == where_val then
                        for k, v in pairs(updates) do
                            r[k] = v
                        end
                        count = count + 1
                    end
                end
                return nil
            end

            -- No WHERE clause at all: bulk update every row (used by updateMany tests)
            local setOnly = string.match(query_str, "^UPDATE%s+[%w_]+%s+SET%s+(.+)$")
            if setOnly then
                local updates = {}
                for part in string.gmatch(setOnly, "[^,]+") do
                    local col, val = string.match(part, "([%w_]+)%s*=%s*(.-)%s*$")
                    if col and val then
                        val = string.gsub(val, "^%s*['\"]", "")
                        val = string.gsub(val, "['\"]%s*$", "")
                        updates[col] = val
                    end
                end
                for _, r in ipairs(mock_db_rows[tableName]) do
                    for k, v in pairs(updates) do
                        r[k] = v
                    end
                end
                return nil
            end
        end
        return false
    elseif string.match(upper, "^DELETE") then
        local tableName = string.match(query_str, "DELETE FROM%s+([%w_]+)")
        if tableName and mock_db_rows[tableName] then
            local where_col, where_val = string.match(query_str, "WHERE%s+([%w_]+)%s*=%s*['\"]?(.-)['\"]?%s*$")
            if where_col then
                where_val = string.gsub(where_val, "['\"]", "")
                local keep = {}
                for _, r in ipairs(mock_db_rows[tableName]) do
                    if r[where_col] ~= where_val then
                        table.insert(keep, r)
                    end
                end
                mock_db_rows[tableName] = keep
                return nil
            end

            -- No WHERE clause at all: bulk delete every row (used by deleteMany tests)
            if not string.find(upper, "WHERE") then
                mock_db_rows[tableName] = {}
                return nil
            end
        end
        return false
    elseif string.match(upper, "^BEGIN") or string.match(upper, "^COMMIT") or string.match(upper, "^ROLLBACK") then
        return nil
    end
    
    return nil
end

function sql.LastError()
    return mock_last_error or mock_error_message or "Unknown SQL error"
end

function sql.SQLStr(str)
    return "'" .. string.gsub(str, "'", "''") .. "'"
end

-- Test Framework Helpers
local current_suite = ""
local test_failed = false

local function describe(name, fn)
    current_suite = name
    print("\n--- Suite: " .. name .. " ---")
    local ok, err = pcall(fn)
    if not ok then
        print("  Error running suite: " .. tostring(err))
        testFailed("Suite failed: " .. name)
    end
end

local function it(name, fn)
    local ok, err = pcall(fn)
    if ok then
        print("  [PASS] " .. name)
    else
        print("  [FAIL] " .. name .. " -- " .. tostring(err))
        testFailed(current_suite .. " -> " .. name .. ": " .. tostring(err))
    end
end

local function assert_eq(actual, expected, msg)
    if actual ~= expected then
        error(string.format("Expected '%s', got '%s'. %s", tostring(expected), tostring(actual), msg or ""), 2)
    end
end

local function assert_true(val, msg)
    if not val then
        error(string.format("Expected true, got false/nil. %s", msg or ""), 2)
    end
end

local function assert_false(val, msg)
    if val then
        error(string.format("Expected false, got true. %s", msg or ""), 2)
    end
end

-- Require Mock
function include(path)
    local content = readProjectFile("lua/" .. path)
    local fn, err = load(content, "lua/" .. path)
    if not fn then
        error("Failed to load " .. path .. ": " .. tostring(err))
    end
    return fn()
end

local function initTestDB()
    local dbLib = include("spectrumdb/database.lua")
    dbLib.Drivers = dbLib.Drivers or {}
    dbLib.Drivers.SQLite = include("spectrumdb/driver_sqlite.lua")
    return dbLib.new({ driver = "sqlite" })
end

local function initTestDBWith(extraConfig)
    local dbLib = include("spectrumdb/database.lua")
    dbLib.Drivers = dbLib.Drivers or {}
    dbLib.Drivers.SQLite = include("spectrumdb/driver_sqlite.lua")

    local cfg = { driver = "sqlite" }
    for k, v in pairs(extraConfig or {}) do cfg[k] = v end
    return dbLib.new(cfg)
end

local QueryBuilder = include("spectrumdb/query_builder.lua")

--------------------------------------------------------------------------------
-- 1. QUERY BUILDER & SANITIZATION TEST SUITE
--------------------------------------------------------------------------------
describe("Query Builder & Sanitization", function()
    local db = initTestDB()

    it("should escape strings, numbers, booleans safely", function()
        local s, _ = db.driver:escape("hello'world", db.Types.STRING)
        assert_eq(s, "'hello''world'", "String escaping is unsafe")
        
        local f, _ = db.driver:escape(123.45, db.Types.FLOAT)
        assert_eq(f, "123.45", "Float serialization is incorrect")
        
        local t, _ = db.driver:escape(true, db.Types.BOOLEAN)
        assert_eq(t, "1", "Boolean true should map to 1")
        
        local fal, _ = db.driver:escape(false, db.Types.BOOLEAN)
        assert_eq(fal, "0", "Boolean false should map to 0")
    end)

    it("should raise an error when attempting order filters on Vector/Angle", function()
        local schema = {
            id = { type = db.Types.INTEGER, primaryKey = true },
            pos = { type = db.Types.VECTOR }
        }
        
        local sql_str, bindings1, err1 = QueryBuilder.buildWhere(db.driver, schema, {
            pos = Vector(1, 2, 3)
        })
        assert_true(err1 == nil, "Vector equals should be allowed")
        
        local sql_str2, bindings2, err2 = QueryBuilder.buildWhere(db.driver, schema, {
            pos = { gt = Vector(1, 2, 3) }
        })
        assert_true(err2 ~= nil, "Should forbid greater than comparison on Vector")
        assert_true(err2.code == "SPECTRUM_VALIDATION_ERROR", "Error code should be SPECTRUM_VALIDATION_ERROR")
    end)

    it("should translate atomic update operators correctly", function()
        local schema = {
            id = { type = db.Types.INTEGER, primaryKey = true },
            points = { type = db.Types.INTEGER }
        }
        
        local sql_update, bindings, err = QueryBuilder.buildUpdate(db.driver, schema, {
            points = { increment = 10 }
        })
        
        assert_true(err == nil, "Update should not error")
        assert_true(string.find(sql_update, "points = points %+ %?") ~= nil, "Atomic increment not generated correctly: " .. sql_update)
    end)
end)

--------------------------------------------------------------------------------
-- 2. SQLITE DRIVER TEST SUITE (FIFO QUEUE)
--------------------------------------------------------------------------------
describe("SQLite Driver & FIFO Queue", function()
    local db = initTestDB()

    it("should execute queries in strict FIFO order and run callbacks on next tick", function()
        sql.ClearMock()
        
        local execution_order = {}
        
        db:execute("CREATE TABLE IF NOT EXISTS Test1 (id INTEGER)", {}, nil, function()
            table.insert(execution_order, "A")
        end)
        
        db:execute("CREATE TABLE IF NOT EXISTS Test2 (id INTEGER)", {}, nil, function()
            table.insert(execution_order, "B")
        end)
        
        assert_eq(#execution_order, 0, "Callbacks should not execute immediately")
        timer.RunPending()
        
        assert_eq(#execution_order, 2, "Both callbacks should have run")
        assert_eq(execution_order[1], "A", "First query should execute and resolve first")
        assert_eq(execution_order[2], "B", "Second query should execute and resolve second")
    end)

    it("should reject on sql error and differentiate nil results", function()
        sql.ClearMock()
        
        mock_last_error = "Syntax Error near 'SELECT'"
        
        local error_received = nil
        db:execute("SELECT * FROM NonExistent", {}, nil, nil, function(err)
            error_received = err
        end)
        
        timer.RunPending()
        assert_true(error_received ~= nil, "Driver should reject on SQL failure")
        assert_eq(error_received.code, "SPECTRUM_SQL_ERROR", "Error code should be SPECTRUM_SQL_ERROR")
        assert_eq(error_received.message, "Syntax Error near 'SELECT'", "Error message should contain DB last error")
        
        mock_last_error = nil
        local success_received = false
        local results_value = "sentinel"
        
        db:execute("SELECT * FROM EmptyTable", {}, nil, function(res)
            success_received = true
            results_value = res
        end)
        
        timer.RunPending()
        assert_true(success_received, "Query returning empty rows should resolve successfully")
        assert_true(results_value == nil or (type(results_value) == "table" and #results_value == 0), "Empty table should resolve with nil or empty table")
    end)
end)

--------------------------------------------------------------------------------
-- 3. MODEL REGISTER & MIGRATION TEST SUITE
--------------------------------------------------------------------------------
describe("Schema Migrations", function()
    local db = initTestDB()

    it("should run migrations sequentially inside a transaction and update database version", function()
        sql.ClearMock()
        sql.Query("CREATE TABLE IF NOT EXISTS _spectrumdb_migrations (model_name TEXT PRIMARY KEY, version INTEGER, applied_at INTEGER)")
        
        local run_log = {}
        
        local migrationDef = {
            name = "User",
            version = 3,
            schema = {
                id = { type = db.Types.INTEGER, primaryKey = true },
                steamid = { type = db.Types.STRING },
                points = { type = db.Types.INTEGER }
            },
            migrations = {
                [1] = function(db_mgr)
                    table.insert(run_log, "v1")
                    db_mgr:exec("CREATE TABLE User (id INTEGER PRIMARY KEY, steamid TEXT)")
                end,
                [2] = function(db_mgr)
                    table.insert(run_log, "v2")
                    db_mgr:exec("ALTER TABLE User ADD COLUMN points INTEGER DEFAULT 0")
                end,
                [3] = function(db_mgr)
                    table.insert(run_log, "v3")
                    db_mgr:exec("ALTER TABLE User ADD COLUMN extra TEXT")
                end
            }
        }
        
        local Migrator = include("spectrumdb/migrator.lua")
        local ok, err = pcall(function()
            Migrator.run(db, migrationDef)
        end)
        
        assert_true(ok, "Migrations should complete successfully: " .. tostring(err))
        assert_eq(#run_log, 3, "All three migration stages should run")
        assert_eq(run_log[1], "v1", "v1 should run first")
        assert_eq(run_log[2], "v2", "v2 should run second")
        assert_eq(run_log[3], "v3", "v3 should run third")
        
        local res = sql.Query("SELECT * FROM _spectrumdb_migrations WHERE model_name = 'User'")
        assert_true(res ~= nil and #res == 1, "Migration log should contain one row for 'User'")
        assert_eq(res[1].version, "3", "Database version should be updated to 3")
    end)

    it("should rollback completely if a migration step fails", function()
        sql.ClearMock()
        sql.Query("CREATE TABLE IF NOT EXISTS _spectrumdb_migrations (model_name TEXT PRIMARY KEY, version INTEGER, applied_at INTEGER)")
        
        local run_log = {}
        
        local migrationDef = {
            name = "TestRollback",
            version = 2,
            schema = {
                id = { type = db.Types.INTEGER, primaryKey = true }
            },
            migrations = {
                [1] = function(db_mgr)
                    table.insert(run_log, "v1")
                    db_mgr:exec("CREATE TABLE TestRollback (id INTEGER)")
                end,
                [2] = function(db_mgr)
                    table.insert(run_log, "v2")
                    mock_last_error = "Force migration failure"
                    db_mgr:exec("ALTER TABLE TestRollback ADD COLUMN bad TEXT")
                end
            }
        }
        
        local Migrator = include("spectrumdb/migrator.lua")
        local ok, err = pcall(function()
            Migrator.run(db, migrationDef)
        end)
        
        mock_last_error = nil
        
        assert_false(ok, "Migration runner should throw an error on step failure")
        local res = sql.Query("SELECT * FROM _spectrumdb_migrations WHERE model_name = 'TestRollback'")
        assert_true(res ~= nil and #res == 1 and res[1].version == "1", "Failed migration should remain at version 1")
    end)
end)

--------------------------------------------------------------------------------
-- 4. MODEL UPSERT & NESTED WRITES TEST SUITE
--------------------------------------------------------------------------------
describe("Model Upsert & Nested Writes", function()
    local db = initTestDB()

    it("should upsert a record (create then update)", function()
        sql.ClearMock()
        
        local User = db:defineModel("User", {
            version = 1,
            schema = {
                id = { type = db.Types.INTEGER, primaryKey = true, autoIncrement = true },
                steamid = { type = db.Types.STRING, unique = true, required = true },
                name = { type = db.Types.STRING, default = "GMod Player" },
                points = { type = db.Types.INTEGER, default = 0 }
            },
            migrations = {
                [1] = function(db_mgr)
                    db_mgr:exec("CREATE TABLE User (id INTEGER PRIMARY KEY AUTOINCREMENT, steamid TEXT UNIQUE, name TEXT, points INTEGER)")
                end
            }
        })
        
        local created = nil
        User:upsert({
            where = { steamid = "STEAM_0:1:999" },
            create = { steamid = "STEAM_0:1:999", name = "CreateName", points = 10 },
            update = { name = "UpdateName" }
        }, function(u) created = u end, function(e) print("UPSERT1 ERROR:", e.code, e.message) end)
        
        while timer.RunPending() do end
        assert_true(created ~= nil, "Upsert should create record if not exists")
        assert_eq(created.name, "CreateName")
        
        local updated = nil
        User:upsert({
            where = { steamid = "STEAM_0:1:999" },
            create = { steamid = "STEAM_0:1:999", name = "CreateName", points = 10 },
            update = { name = "UpdateName", points = 20 }
        }, function(u) updated = u end, function(e) print("UPSERT2 ERROR:", e.code, e.message) end)
        
        while timer.RunPending() do end
        assert_true(updated ~= nil, "Upsert should update record if it exists")
        assert_eq(updated.name, "UpdateName")
        assert_eq(tostring(updated.points), "20")
    end)

    it("should write parent and child records in a transaction (nested writes)", function()
        sql.ClearMock()
        sql.Query("CREATE TABLE User (id INTEGER PRIMARY KEY AUTOINCREMENT, steamid TEXT UNIQUE, name TEXT, points INTEGER)")
        
        local User = db.models.User
        User.relations = User.relations or {}
        User.relations.inventoryItems = {
            type = "hasMany",
            targetModel = "InventoryItem",
            foreignKey = "userId",
            targetField = "id"
        }
        
        local InventoryItem = db:defineModel("InventoryItem", {
            version = 1,
            schema = {
                id = { type = db.Types.INTEGER, primaryKey = true, autoIncrement = true },
                userId = { type = db.Types.INTEGER, references = "User.id", required = true },
                itemName = { type = db.Types.STRING, required = true },
                quantity = { type = db.Types.INTEGER, default = 1 }
            },
            migrations = {
                [1] = function(db_mgr)
                    db_mgr:exec("CREATE TABLE InventoryItem (id INTEGER PRIMARY KEY AUTOINCREMENT, userId INTEGER, itemName TEXT, quantity INTEGER)")
                end
            }
        })
        
        while timer.RunPending() do end
        
        local user = nil
        User:create({
            data = {
                steamid = "STEAM_0:1:888",
                name = "ParentUser",
                inventoryItems = {
                    create = {
                        { itemName = "Shield", quantity = 1 },
                        { itemName = "Sword", quantity = 2 }
                    }
                }
            }
        }, function(u) user = u end, function(e) print("NESTED CREATE ERROR:", e.code, e.message) end)
        
        while timer.RunPending() do end
        assert_true(user ~= nil, "Nested write create should succeed")
        
        local items = sql.Query("SELECT * FROM InventoryItem WHERE userId = " .. user.id)
        assert_true(items ~= nil and #items == 2, "Should insert 2 nested inventory items")
        assert_eq(items[1].itemName, "Shield")
        assert_eq(items[2].itemName, "Sword")
    end)
end)

--------------------------------------------------------------------------------
-- 5. EXTENDED SCHEMA VALIDATIONS & ADVANCED ARCHITECTURE TESTS
--------------------------------------------------------------------------------
describe("Extended Schema & Transactions", function()
    local db = initTestDB()

    it("should reject nested transactions to prevent deadlocks", function()
        local err_obj = nil
        db:transaction(function(tx, commit, rollback)
            db:transaction(function(tx2, c2, r2)
                c2()
            end, nil, function(err)
                err_obj = err
                rollback(err)
            end)
        end)
        while timer.RunPending() do end
        assert_true(err_obj ~= nil)
        assert_eq(err_obj.code, "SPECTRUM_NESTED_TRANSACTION_ERROR")
    end)

    it("should dynamically resolve relation target defined after source model", function()
        sql.ClearMock()
        
        local Source = db:defineModel("Source", {
            version = 1,
            schema = {
                id = { type = db.Types.INTEGER, primaryKey = true },
                targetId = { type = db.Types.INTEGER, references = "Target.id" }
            },
            migrations = { [1] = function(db_mgr) db_mgr:exec("CREATE TABLE Source (id INTEGER PRIMARY KEY, targetId INTEGER)") end }
        })
        
        local Target = db:defineModel("Target", {
            version = 1,
            schema = {
                id = { type = db.Types.INTEGER, primaryKey = true },
                name = { type = db.Types.STRING }
            },
            migrations = { [1] = function(db_mgr) db_mgr:exec("CREATE TABLE Target (id INTEGER PRIMARY KEY, name TEXT)") end }
        })
        
        sql.Query("INSERT INTO Target (id, name) VALUES (1, 'LazyTarget')")
        sql.Query("INSERT INTO Source (id, targetId) VALUES (10, 1)")
        
        local resolved = nil
        Source:findUnique({
            where = { id = 10 },
            include = { target = true }
        }, function(res)
            resolved = res
        end)
        
        while timer.RunPending() do end
        assert_true(resolved ~= nil)
        assert_true(resolved.target ~= nil)
        assert_eq(resolved.target.name, "LazyTarget")
        
        assert_true(Source.relations["target"] ~= nil)
    end)

    it("should isolate non-transactional queries while transaction is running", function()
        sql.ClearMock()
        
        local User = db:defineModel("User", {
            version = 1,
            schema = {
                id = { type = db.Types.INTEGER, primaryKey = true, autoIncrement = true },
                steamid = { type = db.Types.STRING, unique = true },
                name = { type = db.Types.STRING }
            },
            migrations = { [1] = function(db_mgr) db_mgr:exec("CREATE TABLE User (id INTEGER PRIMARY KEY AUTOINCREMENT, steamid TEXT UNIQUE, name TEXT)") end }
        })

        sql.Query("CREATE TABLE User (id INTEGER PRIMARY KEY AUTOINCREMENT, steamid TEXT UNIQUE, name TEXT, points INTEGER)")
        
        local execution_order = {}
        
        db:transaction(function(tx, commit, rollback)
            tx.User:create({ steamid = "STEAM_0:1:111", name = "TxUser" }, function()
                table.insert(execution_order, "TX_CREATE")
                commit()
            end, rollback)
        end)
        
        User:findMany(nil, function()
            table.insert(execution_order, "EXT_FIND")
        end)
        
        while timer.RunPending() do end
        
        assert_eq(execution_order[1], "TX_CREATE", "Transaction should complete before external query")
        assert_eq(execution_order[2], "EXT_FIND", "External query should run after transaction")
        
        assert_eq(#db.scheduler.deferredQueue, 0, "Deferred queue should be empty")
    end)
end)

--------------------------------------------------------------------------------
-- 6. ASYNC MIGRATIONS & DRIVER FALLBACK TEST SUITE
--------------------------------------------------------------------------------
describe("Async Migrations & Driver Fallback", function()
    local dbLib = include("spectrumdb/database.lua")
    dbLib.Drivers = dbLib.Drivers or {}
    dbLib.Drivers.SQLite = include("spectrumdb/driver_sqlite.lua")
    dbLib.Drivers.MySQLOO = include("spectrumdb/driver_mysqloo.lua")
    
    it("should successfully run Migrator.runAll end-to-end with async driver", function()
        sql.ClearMock()
        
        -- Create a dummy async driver by extending SQLite to pretend to be async
        local MockAsyncDriver = {}
        MockAsyncDriver.__index = MockAsyncDriver
        function MockAsyncDriver.new(db)
            local inst = setmetatable({}, MockAsyncDriver)
            inst.db_instance = db
            inst.dialect = dbLib.Drivers.SQLite.new(db).dialect
            return inst
        end
        function MockAsyncDriver:escape(val, dataType)
            return dbLib.Drivers.SQLite.new(self.db_instance):escape(val, dataType)
        end
        function MockAsyncDriver:connect(config, onReady, onError)
            timer.Simple(0, onReady)
        end
        -- execute simulates async
        function MockAsyncDriver:execute(query_str, bindings, onSuccess, onError)
            local res = sql.Query(query_str)
            if res == false then
                timer.Simple(0, function() onError({message = sql.LastError(), sql = query_str}) end)
            else
                timer.Simple(0, function() onSuccess(res) end)
            end
        end
        
        dbLib.Drivers.MockAsync = MockAsyncDriver
        
        local db = dbLib.new({ driver = "mockasync" })
        local TestModel = db:defineModel("AsyncModel", {
            version = 1,
            schema = { id = { type = db.Types.INTEGER, primaryKey = true } },
            migrations = { [1] = function(mgr) mgr:exec("CREATE TABLE AsyncModel (id INTEGER PRIMARY KEY)") end }
        })
        
        while timer.RunPending() do end
        
        local res = sql.Query("SELECT * FROM _spectrumdb_migrations WHERE model_name = 'AsyncModel'")
        assert_true(res ~= nil and #res == 1, "Migration log should contain one row for 'AsyncModel'")
        assert_eq(tostring(res[1].version), "1", "Database version should be 1")
    end)
    
    it("should fallback to SQLite when mysqloo module is missing or connection fails", function()
        sql.ClearMock()
        
        -- ensure mysqloo is nil
        mysqloo = nil
        
        local db = dbLib.new({ driver = "mysqloo", fallbackToSQLite = true })
        -- Since mysqloo is nil, it should immediately fallback to SQLite
        while timer.RunPending() do end
        
        assert_true(db._ready, "Database should be ready after fallback")
        assert_true(db.driver ~= nil, "Driver should not be nil")
        assert_true(db.driver.executeSync ~= nil, "Driver should be SQLite which has executeSync")
    end)
    
    it("should fallback to SQLite when tmysql4 module is missing", function()
        sql.ClearMock()
        tmysql = nil
        
        local db = dbLib.new({ driver = "tmysql4", fallbackToSQLite = true })
        while timer.RunPending() do end
        
        assert_true(db._ready, "Database should be ready after fallback")
        assert_true(db.driver ~= nil, "Driver should not be nil")
        assert_true(db.driver.executeSync ~= nil, "Driver should be SQLite which has executeSync")
    end)
end)

--------------------------------------------------------------------------------
-- 7. SCHEMA MIGRATOR DIFFING
--------------------------------------------------------------------------------
describe("SchemaMigrator Diffing", function()
    local db = initTestDB()
    local SchemaMigrator = include("spectrumdb/schema_migrator.lua")
    
    it("should generate ADD COLUMN statements for missing columns", function()
        sql.ClearMock()
        sql.Query("CREATE TABLE DiffTest (id INTEGER PRIMARY KEY)")
        
        local schema = {
            id = { type = db.Types.INTEGER, primaryKey = true },
            newCol = { type = db.Types.STRING, default = "test" },
            points = { type = db.Types.INTEGER, default = 0 }
        }
        
        local success_called = false
        SchemaMigrator.diff(db, "DiffTest", schema, function()
            success_called = true
        end)
        
        while timer.RunPending() do end
        
        assert_true(success_called, "Diffing should succeed")
        
        -- Check if ADD COLUMN queries were executed
        local has_newCol = false
        local has_points = false
        
        for _, q in ipairs(mock_query_log) do
            if string.find(q, "ALTER TABLE DiffTest ADD COLUMN newCol") then
                has_newCol = true
            elseif string.find(q, "ALTER TABLE DiffTest ADD COLUMN points") then
                has_points = true
            end
        end
        
        assert_true(has_newCol, "Should generate ADD COLUMN for newCol")
        assert_true(has_points, "Should generate ADD COLUMN for points")
    end)
end)

--------------------------------------------------------------------------------
-- 8. AUDIT FIX REGRESSION SUITE
--------------------------------------------------------------------------------
describe("Audit Fixes: Bulk Guard Rails", function()
    local db = initTestDB()

    it("should reject update()/delete() with an empty where and allow updateMany()/deleteMany() for intentional bulk ops", function()
        sql.ClearMock()

        local Item = db:defineModel("GuardItem", {
            version = 1,
            schema = {
                id = { type = db.Types.INTEGER, primaryKey = true, autoIncrement = true },
                status = { type = db.Types.STRING, default = "pending" }
            },
            migrations = {
                [1] = function(db_mgr) db_mgr:exec("CREATE TABLE GuardItem (id INTEGER PRIMARY KEY AUTOINCREMENT, status TEXT)") end
            }
        })
        while timer.RunPending() do end

        Item:create({ status = "pending" })
        Item:create({ status = "pending" })
        Item:create({ status = "pending" })
        while timer.RunPending() do end

        -- update()/delete() must refuse an empty where -- this used to silently
        -- become a full-table UPDATE/DELETE.
        local updateErr, deleteErr = nil, nil
        Item:update({ where = {}, data = { status = "wiped" } }, nil, function(e) updateErr = e end)
        Item:delete({ where = {} }, nil, function(e) deleteErr = e end)
        while timer.RunPending() do end

        assert_true(updateErr ~= nil and updateErr.code == "SPECTRUM_VALIDATION_ERROR", "update() with empty where should be rejected")
        assert_true(deleteErr ~= nil and deleteErr.code == "SPECTRUM_VALIDATION_ERROR", "delete() with empty where should be rejected")

        local stillThree = nil
        Item:findMany({}, function(rows) stillThree = rows end)
        while timer.RunPending() do end
        assert_eq(#stillThree, 3, "Rows must be untouched after the rejected calls")

        -- updateMany()/deleteMany() are the explicit bulk escape hatches.
        local bulkUpdateOk = false
        Item:updateMany({ where = {}, data = { status = "archived" } }, function() bulkUpdateOk = true end, function(e) print("updateMany error", e.message) end)
        while timer.RunPending() do end
        assert_true(bulkUpdateOk, "updateMany() should succeed with an empty where")

        local allArchived = nil
        Item:findMany({}, function(rows) allArchived = rows end)
        while timer.RunPending() do end
        for _, row in ipairs(allArchived) do
            assert_eq(row.status, "archived", "updateMany should have updated every row")
        end

        local bulkDeleteOk = false
        Item:deleteMany({ where = {} }, function() bulkDeleteOk = true end, function(e) print("deleteMany error", e.message) end)
        while timer.RunPending() do end
        assert_true(bulkDeleteOk, "deleteMany() should succeed with an empty where")

        local afterDelete = nil
        Item:findMany({}, function(rows) afterDelete = rows end)
        while timer.RunPending() do end
        assert_eq(#afterDelete, 0, "deleteMany() should have removed every row")
    end)
end)

describe("Audit Fixes: Transaction Queueing", function()
    local db = initTestDB()

    it("should queue a second concurrent transaction instead of rejecting it, running both to completion in order", function()
        sql.ClearMock()

        local Counter = db:defineModel("Counter", {
            version = 1,
            schema = {
                id = { type = db.Types.INTEGER, primaryKey = true, autoIncrement = true },
                value = { type = db.Types.INTEGER, default = 0 }
            },
            migrations = {
                [1] = function(db_mgr) db_mgr:exec("CREATE TABLE Counter (id INTEGER PRIMARY KEY AUTOINCREMENT, value INTEGER)") end
            }
        })
        while timer.RunPending() do end

        Counter:create({ value = 1 })
        while timer.RunPending() do end

        local order = {}
        local err1, err2 = nil, nil

        db:transaction(function(tx, commit, rollback)
            tx.Counter:update({ where = { id = 1 }, data = { value = 10 } }, function()
                table.insert(order, "TX1")
                commit()
            end, rollback)
        end, nil, function(e) err1 = e end)

        -- Fired immediately after, while the first transaction is still open --
        -- this must NOT be rejected as a nested transaction. It should queue and
        -- run once the first one commits.
        db:transaction(function(tx, commit, rollback)
            tx.Counter:update({ where = { id = 1 }, data = { value = 20 } }, function()
                table.insert(order, "TX2")
                commit()
            end, rollback)
        end, nil, function(e) err2 = e end)

        while timer.RunPending() do end

        assert_true(err1 == nil, "First transaction should not error")
        assert_true(err2 == nil, "Second (queued) transaction should not be rejected as nested")
        assert_eq(order[1], "TX1", "First transaction should complete first")
        assert_eq(order[2], "TX2", "Second transaction should complete after the first")

        local final = nil
        Counter:findUnique({ where = { id = 1 } }, function(inst) final = inst end)
        while timer.RunPending() do end
        assert_eq(tostring(final.value), "20", "Second transaction's write should have applied after the first committed")
    end)
end)

describe("Audit Fixes: lastInsertId Create Path", function()
    local db = initTestDB()

    it("should look up a newly created record via the driver's lastInsertId instead of ORDER BY ... LIMIT 1", function()
        sql.ClearMock()

        local Log = db:defineModel("LogEntry", {
            version = 1,
            schema = {
                id = { type = db.Types.INTEGER, primaryKey = true, autoIncrement = true },
                message = { type = db.Types.STRING }
            },
            migrations = {
                [1] = function(db_mgr) db_mgr:exec("CREATE TABLE LogEntry (id INTEGER PRIMARY KEY AUTOINCREMENT, message TEXT)") end
            }
        })
        while timer.RunPending() do end

        local created = nil
        Log:create({ message = "hello" }, function(inst) created = inst end, function(e) print("create error", e.message) end)
        while timer.RunPending() do end

        assert_true(created ~= nil, "Create should succeed")
        assert_eq(created.message, "hello")

        local usedOrderByFallback = false
        for _, q in ipairs(mock_query_log) do
            if string.find(q, "ORDER BY id DESC LIMIT 1") then
                usedOrderByFallback = true
            end
        end
        assert_false(usedOrderByFallback, "Create should use lastInsertId, not the racy ORDER BY DESC LIMIT 1 fallback")
    end)
end)

describe("Audit Fixes: Cache Immutability", function()
    it("should not let a mutated cached instance corrupt what other callers read back", function()
        sql.ClearMock()

        local dbLib = include("spectrumdb/database.lua")
        dbLib.Drivers = dbLib.Drivers or {}
        dbLib.Drivers.SQLite = include("spectrumdb/driver_sqlite.lua")
        local db = dbLib.new({ driver = "sqlite", enableCache = true, CacheTTL = 30 })

        local Doc = db:defineModel("CacheDoc", {
            version = 1,
            schema = {
                id = { type = db.Types.INTEGER, primaryKey = true, autoIncrement = true },
                title = { type = db.Types.STRING }
            },
            migrations = {
                [1] = function(db_mgr) db_mgr:exec("CREATE TABLE CacheDoc (id INTEGER PRIMARY KEY AUTOINCREMENT, title TEXT)") end
            }
        })
        while timer.RunPending() do end

        Doc:create({ title = "Original" })
        while timer.RunPending() do end

        local first = nil
        Doc:findUnique({ where = { id = 1 } }, function(inst) first = inst end)
        while timer.RunPending() do end
        assert_true(first ~= nil, "First lookup should find the record")
        assert_eq(first.title, "Original")

        -- Simulate one addon mutating the instance it got back (a plain field
        -- assignment, without calling :save()). This must not corrupt what the
        -- cache hands back to a second, unrelated caller.
        first.title = "Mutated-By-Addon-A"

        local second = nil
        Doc:findUnique({ where = { id = 1 } }, function(inst) second = inst end)
        while timer.RunPending() do end

        assert_true(second ~= nil, "Second lookup should hit the cache")
        assert_eq(second.title, "Original", "Cached read must not reflect another caller's local mutation")
        assert_true(first ~= second, "Each caller should get its own instance, not a shared one")
    end)
end)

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
        assert_true(elapsed < 0.01, "invalidate() must not scan the whole store; took " .. tostring(elapsed) .. "s")
        assert_eq(cache:keyCount("Bulk"), 4000, "Bulk keys must be untouched")
    end)
end)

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

    it("keeps the live count in step with invalidation", function()
        local db = initTestDBWith({ CacheMaxEntries = 10 })
        local cache = db.cache

        cache:set(cache:buildKey("Counted", "query", "a"), 1)
        cache:set(cache:buildKey("Counted", "id", 1), 1)
        cache:set(cache:buildKey("Other", "query", "b"), 1)

        cache:invalidate("Counted")

        assert_eq(cache:size(), 1, "invalidate() must decrement the live count, not leave it drifting")
    end)
end)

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
        timer.RunPending()
    end)
end)

--------------------------------------------------------------------------------
-- PER-QUERY CACHE OPT-OUT
--------------------------------------------------------------------------------
describe("Per-query cache opt-out", function()
    local function countSelects()
        local n = 0
        for _, q in ipairs(mock_query_log) do
            if string.find(q, "SELECT", 1, true) and string.find(q, "FROM OptOut", 1, true) then
                n = n + 1
            end
        end
        return n
    end

    local function defineOptOutModel(db)
        local M = db:defineModel("OptOut", {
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
        timer.RunPending()
        M:create({ data = { name = "a" } })
        for _ = 1, 3 do timer.RunPending() end
        return M
    end

    it("serves the second identical read from cache by default", function()
        sql.ClearMock()
        local db = initTestDBWith({ enableCache = true })
        local OptOut = defineOptOutModel(db)

        OptOut:findUnique({ where = { name = "a" } })
        for _ = 1, 2 do timer.RunPending() end
        local afterFirst = countSelects()

        OptOut:findUnique({ where = { name = "a" } })
        for _ = 1, 2 do timer.RunPending() end

        assert_eq(countSelects(), afterFirst, "The second identical read should be served from cache")
    end)

    it("always hits the database when cache = false", function()
        sql.ClearMock()
        local db = initTestDBWith({ enableCache = true })
        local OptOut = defineOptOutModel(db)

        OptOut:findUnique({ where = { name = "a" }, cache = false })
        for _ = 1, 2 do timer.RunPending() end
        local afterFirst = countSelects()

        OptOut:findUnique({ where = { name = "a" }, cache = false })
        for _ = 1, 2 do timer.RunPending() end

        assert_eq(countSelects(), afterFirst + 1, "cache = false must force a fresh query")
    end)

    it("honours cache = false on findMany too", function()
        sql.ClearMock()
        local db = initTestDBWith({ enableCache = true })
        local OptOut = defineOptOutModel(db)

        OptOut:findMany({ where = { name = "a" }, cache = false })
        for _ = 1, 2 do timer.RunPending() end
        local afterFirst = countSelects()

        OptOut:findMany({ where = { name = "a" }, cache = false })
        for _ = 1, 2 do timer.RunPending() end

        assert_eq(countSelects(), afterFirst + 1, "cache = false must force a fresh query on findMany")
    end)
end)

--------------------------------------------------------------------------------
-- TASK METADATA
--------------------------------------------------------------------------------
describe("Task metadata", function()
    local function headTask(db, priority)
        local q = db.scheduler.queues[priority]
        return q.items[q.head]
    end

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
        local writeTask = headTask(db, 1)
        assert_true(writeTask ~= nil, "The insert should be sitting in the normal queue")
        assert_true(writeTask.meta ~= nil, "Every task must carry metadata")
        assert_true(writeTask.meta.tables["Tagged"] == true, "The insert must declare the Tagged table")
        assert_true(writeTask.meta.isWrite == true, "The insert must be flagged as a write")
        for _ = 1, 3 do timer.RunPending() end

        Tagged:findMany({})
        local readTask = headTask(db, 1)
        assert_true(readTask.meta.tables["Tagged"] == true, "The select must declare the Tagged table")
        assert_true(readTask.meta.isWrite == false, "The select must not be flagged as a write")
        timer.RunPending()
    end)

    it("leaves the footprint unknown for rawQuery", function()
        sql.ClearMock()
        local db = initTestDB()
        db:rawQuery("SELECT 1", {}, 1)
        local task = headTask(db, 1)
        assert_true(task.meta == nil or task.meta.tables == nil, "rawQuery cannot know its footprint and must not claim one")
        timer.RunPending()
    end)

    it("classifies transaction control statements from metadata", function()
        sql.ClearMock()
        local db = initTestDB()
        db:execute("BEGIN TRANSACTION", {}, "TX_TEST", nil, nil, 0, { kind = "BEGIN" })
        local task = headTask(db, 0)
        assert_eq(task.meta.kind, "BEGIN", "BEGIN must be classified from metadata")
        timer.RunPending()
        assert_eq(db.scheduler.activeTx, "TX_TEST", "The scheduler must open the transaction from the metadata kind")

        db:execute("COMMIT", {}, "TX_TEST", nil, nil, 0, { kind = "COMMIT" })
        timer.RunPending()
        assert_true(db.scheduler.activeTx == nil, "COMMIT must close the transaction")
    end)

    it("still classifies a raw BEGIN that carries no metadata", function()
        sql.ClearMock()
        local db = initTestDB()
        db:rawQuery("  begin transaction", {}, 0)
        timer.RunPending()
        assert_true(db.scheduler.activeTx ~= nil, "A raw BEGIN must still open a transaction")

        db:rawQuery("ROLLBACK", {}, 0)
        timer.RunPending()
        assert_true(db.scheduler.activeTx == nil, "A raw ROLLBACK must still close it")
    end)
end)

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
            -- Deliberately never commits.
        end)

        for _ = 1, 3 do timer.RunPending() end

        assert_true(crateRead, "A read on an unlocked table must not wait for the transaction")
        assert_false(walletRead, "A read on the locked table must be deferred")
    end)

    it("defers an unrelated write on SQLite, which has one connection", function()
        sql.ClearMock()
        local db = initTestDB()
        assert_false(db.driver.capabilities.concurrentSessions, "The SQLite driver must not claim concurrent sessions")

        local Wallet, Crate = defineTwoModels(db)
        local crateWritten = false

        db:transaction({ tables = { "Wallet" } }, function(tx, commit)
            Crate:create({ data = { item = "hat" } }, function() crateWritten = true end)
        end)

        for _ = 1, 3 do timer.RunPending() end

        assert_false(crateWritten, "On one connection an unrelated write would be swallowed by the open transaction")
    end)

    it("lets an unrelated write run when the driver has concurrent sessions", function()
        sql.ClearMock()
        local db = initTestDB()
        db.driver.capabilities.concurrentSessions = true

        local Wallet, Crate = defineTwoModels(db)
        local crateWritten = false

        db:transaction({ tables = { "Wallet" } }, function(tx, commit)
            Crate:create({ data = { item = "hat" } }, function() crateWritten = true end)
        end)

        for _ = 1, 3 do timer.RunPending() end

        assert_true(crateWritten, "With per-session connections an unrelated write must not wait")
    end)

    it("still locks globally when the transaction declares no tables", function()
        sql.ClearMock()
        local db = initTestDB()
        local Wallet, Crate = defineTwoModels(db)

        local crateRead = false
        db:transaction(function(tx, commit)
            Crate:findMany({}, function() crateRead = true end)
        end)

        for _ = 1, 3 do timer.RunPending() end

        assert_false(crateRead, "An undeclared transaction keeps the conservative global lock")
    end)

    it("releases the lock and drains deferred work on commit", function()
        sql.ClearMock()
        local db = initTestDB()
        local Wallet, Crate = defineTwoModels(db)

        local walletRead = false
        db:transaction({ tables = { "Wallet" } }, function(tx, commit)
            Wallet:findMany({}, function() walletRead = true end)
            commit()
        end)

        for _ = 1, 5 do timer.RunPending() end

        assert_true(db.scheduler.activeTx == nil, "COMMIT must release the lock")
        assert_true(walletRead, "Work deferred by the lock must run once it is released")
    end)
end)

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
        for _ = 1, 5 do timer.RunPending() end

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
        for _ = 1, 5 do timer.RunPending() end

        local stillPinned = false
        for _ in pairs(db.driver.sessions) do stillPinned = true end
        assert_false(stillPinned, "The pool slot must go back to the pool after COMMIT")
    end)

    it("does not pin anything for queries outside a transaction", function()
        sql.ClearMock()
        local db = initTestDB()
        db.driver = makePooledDriver(db)

        db:rawQuery("SELECT 1", {}, 1)
        db:rawQuery("SELECT 2", {}, 1)
        for _ = 1, 3 do timer.RunPending() end

        local pinned = false
        for _ in pairs(db.driver.sessions) do pinned = true end
        assert_false(pinned, "Non-transactional queries must keep round-robining across the pool")
    end)
end)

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

        -- The mocked SysTime advances 1ms per call, so a handful of checks
        -- pushes us past the 50ms timeout.
        for _ = 1, 80 do
            db.scheduler:checkTransactionTimeout()
        end
        timer.RunPending()

        assert_true(db.scheduler.activeTx == nil, "The watchdog must release the lock")
        assert_true(failure ~= nil, "The overrunning transaction must be reported as failed")
        assert_eq(failure.code, "SPECTRUM_TRANSACTION_TIMEOUT", "Timeout must have its own error code")
    end)

    it("frees work the dead transaction was blocking", function()
        sql.ClearMock()
        local db = initTestDBWith({ TransactionTimeout = 0.05 })
        local Held = db:defineModel("Held2", {
            version = 1,
            schema = {
                id = { type = db.Types.INTEGER, primaryKey = true, autoIncrement = true },
                v = { type = db.Types.INTEGER, default = 0 }
            },
            migrations = {
                [1] = function(db_mgr)
                    db_mgr:exec("CREATE TABLE Held2 (id INTEGER PRIMARY KEY AUTOINCREMENT, v INTEGER)")
                end
            }
        })
        timer.RunPending()

        local blockedRead = false
        db:transaction({ tables = { "Held2" } }, function(tx, commit)
            Held:findMany({}, function() blockedRead = true end)
        end)

        timer.RunPending()
        assert_false(blockedRead, "The read on the locked table must be waiting")

        for _ = 1, 80 do
            db.scheduler:checkTransactionTimeout()
        end
        for _ = 1, 3 do timer.RunPending() end

        assert_true(blockedRead, "Once the lock is released the deferred read must run")
    end)

    it("does not fire when the timeout is disabled", function()
        sql.ClearMock()
        local db = initTestDBWith({ TransactionTimeout = 0 })
        db.scheduler.activeTx = "TX_NEVER"
        db.scheduler.txStartedAt = SysTime() - 100

        db.scheduler:checkTransactionTimeout()

        assert_eq(db.scheduler.activeTx, "TX_NEVER", "TransactionTimeout = 0 must disable the watchdog")
        db.scheduler.activeTx = nil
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

        for _ = 1, 3 do timer.RunPending() end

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
            tx.Box:create({ data = { item = "hat" } }, function() commit() end, function(err) writeError = err end)
        end, function() committed = true end)

        for _ = 1, 6 do timer.RunPending() end

        assert_true(writeError == nil, "A declared write must not be refused")
        assert_true(committed, "The transaction must commit normally")
    end)

    it("does not enforce anything when no write-set was declared", function()
        sql.ClearMock()
        local db = initTestDB()
        local Purse, Box = defineEnforcedModels(db)

        local writeError = nil
        db:transaction(function(tx, commit)
            tx.Box:create({ data = { item = "hat" } }, function() commit() end, function(err) writeError = err end)
        end)

        for _ = 1, 6 do timer.RunPending() end

        assert_true(writeError == nil, "The undeclared form keeps the global lock and enforces nothing")
    end)
end)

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

    local function countWarnings(warnings, needle)
        local n = 0
        for _, w in ipairs(warnings) do
            if string.find(w, needle, 1, true) then n = n + 1 end
        end
        return n
    end

    it("warns once about a leading-wildcard LIKE", function()
        sql.ClearMock()
        local db, warnings = collectingDB()
        local Scan = defineScanModel(db)

        Scan:findMany({ where = { name = { contains = "abc" } } })
        timer.RunPending()
        Scan:findMany({ where = { name = { contains = "def" } } })
        timer.RunPending()

        assert_true(countWarnings(warnings, "cannot use an index") > 0, "A contains filter must be flagged as a full scan")
        assert_eq(countWarnings(warnings, "cannot use an index"), 1, "The same advice must not be repeated for every call")
    end)

    it("attaches advice to a slow query the first time it is seen", function()
        sql.ClearMock()
        local db, warnings = collectingDB()
        db.config.SlowQueryThreshold = 0

        db:rawQuery("SELECT * FROM Slow", {}, 1)
        timer.RunPending()

        assert_true(countWarnings(warnings, "Slow query detected") > 0, "Slow queries must still be logged")
        assert_true(countWarnings(warnings, "Model:findEach") > 0, "The advice must point at the chunked read API")
    end)

    it("does not repeat the advice for the same statement shape", function()
        sql.ClearMock()
        local db, warnings = collectingDB()
        db.config.SlowQueryThreshold = 0

        db:rawQuery("SELECT * FROM Slow WHERE id = 1", {}, 1)
        timer.RunPending()
        db:rawQuery("SELECT * FROM Slow WHERE id = 2", {}, 1)
        timer.RunPending()

        assert_eq(countWarnings(warnings, "Model:findEach"), 1, "Two statements of the same shape share one piece of advice")
        assert_true(countWarnings(warnings, "Slow query detected") == 2, "The slow-query line itself still logs every time")
    end)
end)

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

        for _ = 1, 12 do timer.RunPending() end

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

    it("stops cleanly on an empty table", function()
        sql.ClearMock()
        local db = initTestDB()
        local Paged = definePagedModel(db)
        stubPagedDriver(db, 0)

        local chunks = 0
        local total = nil
        Paged:findEach({ chunkSize = 10 }, function() chunks = chunks + 1 end, function(count) total = count end)

        for _ = 1, 4 do timer.RunPending() end

        assert_eq(chunks, 0, "An empty table yields no chunks")
        assert_eq(total, 0, "onDone must still fire, with zero rows visited")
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

--------------------------------------------------------------------------------
-- DOCUMENTED CLAIMS
--------------------------------------------------------------------------------
describe("Documented claims", function()
    it("exposes driver capabilities as data", function()
        local db = initTestDB()
        local caps = db:capabilities()
        assert_true(caps ~= nil, "capabilities() must return a table")
        assert_false(caps.nativePrepared, "The SQLite driver has no prepare API")
        assert_true(caps.blocksMainThread, "The SQLite driver runs on the main thread")
        assert_false(caps.concurrentSessions, "The SQLite driver has one connection")
    end)

    it("no longer promises the server can never freeze", function()
        for _, doc in ipairs({ "README.md", "wiki/Concepts-Execution-Engine.md", "wiki/Addon-Integration-Guide.md" }) do
            local text = string.lower(readProjectFile(doc))
            assert_true(string.find(text, "never freeze", 1, true) == nil, doc .. " still claims the server can never freeze")
            assert_true(string.find(text, "never drop frames", 1, true) == nil, doc .. " still claims frames are never dropped")
        end
    end)

    it("no longer claims native prepared statements for every driver", function()
        local readme = readProjectFile("README.md")
        assert_true(string.find(readme, "Native Prepared Statements (`database:prepare()`)", 1, true) == nil,
            "README still makes the blanket prepared-statement claim")
        assert_true(string.find(readme, "nativePrepared", 1, true) ~= nil,
            "README must document the per-driver capability flags")
    end)

    it("publishes the measured per-query overhead", function()
        local readme = readProjectFile("README.md")
        assert_true(string.find(readme, "us/query", 1, true) ~= nil,
            "README must state the measured overhead, not just describe it")
        assert_true(string.find(readme, "fill in from the benchmark", 1, true) == nil,
            "README must carry real numbers, not the placeholder")
    end)
end)

--------------------------------------------------------------------------------
-- COMPATIBILITE LUA 5.1 (LuaJIT de Garry's Mod)
--------------------------------------------------------------------------------
-- Ce banc tourne sur Lua 5.4, la cible sur le LuaJIT 5.1 de GMod. Une syntaxe
-- que 5.4 accepte peut donc passer tous les tests et refuser de compiler en
-- production : c'est arrive avec `goto continue` dans query_builder.lua, qui
-- empechait la bibliotheque entiere de se charger. Ce controle ferme la porte.
describe("Compatibilite Lua 5.1", function()
    local function projectLuaFiles(dir)
        local listing = listProjectLuaFiles(dir)
        local files = {}
        for line in string.gmatch(listing or "", "[^\n]+") do
            table.insert(files, line)
        end
        return files
    end

    -- Les commentaires n'atteignent jamais le parseur : les scanner produirait
    -- des faux positifs des qu'on documente pourquoi une construction est
    -- interdite. On les retire avant analyse.
    local function stripComments(src)
        src = string.gsub(src, "%-%-%[%[.-%]%]", " ")
        src = string.gsub(src, "%-%-[^\n]*", " ")
        return src
    end

    -- Chaque motif : { description, chercheur(source) -> ligne fautive | nil }
    local forbidden = {
        {
            what = "goto (Lua 5.2+)",
            find = function(src) return string.match(src, "[^%w_]goto%s+[%a_][%w_]*") end
        },
        {
            what = "label ::etiquette:: (Lua 5.2+)",
            find = function(src) return string.match(src, "::[%a_][%w_]*::") end
        },
        {
            what = "division entiere // (Lua 5.3+)",
            find = function(src) return string.match(src, "[^%s/]%s*//%s*[^/]") end
        },
        {
            what = "operateurs binaires & | ~ << >> (Lua 5.3+)",
            find = function(src) return string.match(src, "[%w_%)]%s*[<>][<>]%s*[%w_%(]") end
        },
        {
            what = "table.unpack (Lua 5.2+, absent de GMod)",
            find = function(src) return string.match(src, "table%.unpack") end
        },
        {
            what = "table.pack (Lua 5.2+, absent de GMod)",
            find = function(src) return string.match(src, "table%.pack") end
        }
    }

    it("liste bien les sources du depot", function()
        local files = projectLuaFiles("lua")
        assert_true(#files >= 10, "listProjectLuaFiles doit trouver les modules, trouve " .. #files)
    end)

    it("n'utilise aucune syntaxe refusee par le LuaJIT de GMod", function()
        local offenders = {}

        for _, relative in ipairs(projectLuaFiles("lua")) do
            local src = stripComments(readProjectFile(relative))
            for _, rule in ipairs(forbidden) do
                local hit = rule.find(src)
                if hit then
                    table.insert(offenders, string.format("%s -> %s (%s)", relative, rule.what, tostring(hit)))
                end
            end
        end

        assert_eq(#offenders, 0, "Syntaxe incompatible :\n  " .. table.concat(offenders, "\n  "))
    end)
end)

--------------------------------------------------------------------------------
-- MIGRATION SUR BASE VIERGE
--------------------------------------------------------------------------------
describe("Migration sur base vierge", function()
    local function countCreates(tableName)
        local n = 0
        for _, q in ipairs(mock_query_log) do
            if string.find(q, "CREATE TABLE", 1, true) and string.find(q, tableName, 1, true) then
                n = n + 1
            end
        end
        return n
    end

    it("ne cree pas la table deux fois quand une migration v1 la cree deja", function()
        sql.ClearMock()
        local db = initTestDB()

        local ok, err = pcall(function()
            db:defineModel("FreshOne", {
                version = 1,
                schema = {
                    id = { type = db.Types.INTEGER, primaryKey = true, autoIncrement = true },
                    name = { type = db.Types.STRING }
                },
                migrations = {
                    [1] = function(m)
                        m:exec("CREATE TABLE FreshOne (id INTEGER PRIMARY KEY AUTOINCREMENT, name TEXT)")
                    end
                }
            })
        end)
        timer.RunPending()

        assert_true(ok, "defineModel ne doit pas lever sur une base vierge : " .. tostring(err))
        assert_eq(countCreates("FreshOne"), 1, "la table doit etre creee exactement une fois")
    end)

end)

--------------------------------------------------------------------------------
-- ISOLATION DU TYPE PAR OPERATEUR
--------------------------------------------------------------------------------
-- `contains` coerce son operande en STRING. Si cette coercition s'ecrit dans le
-- type du CHAMP plutot que dans celui de l'OPERATEUR, elle fuit sur les
-- operateurs voisins du meme filtre.
--
-- Ce defaut n'est pas testable par l'API publique : la fuite ne se produit que
-- si `contains` est traite avant ses voisins, et pairs() n'ordonne rien. Un test
-- comportemental passerait ou echouerait selon la disposition du hachage -- on
-- l'a verifie, il passait avec le bug present. Le controle est donc structurel.
describe("Isolation du type par operateur", function()
    it("ne reassigne pas le type du champ dans la boucle des operateurs", function()
        local src = readProjectFile("lua/spectrumdb/query_builder.lua")

        -- Analyse ligne par ligne pour ignorer les commentaires : un controle qui
        -- signale la documentation de l'interdiction est inutilisable.
        local offender = nil
        for line in string.gmatch(src, "[^\r\n]+") do
            if not string.match(line, "^%s*%-%-") then
                local hit = string.match(line, "dataType%s*=%s*Types%.[%u_]+")
                if hit then offender = hit break end
            end
        end
        assert_true(offender == nil,
            "buildWhere doit coercer le type de l'operateur, pas celui du champ (trouve : " .. tostring(offender) .. ")")
    end)

    it("type correctement contains et un operateur numerique", function()
        local db = initTestDB()
        local schema = {
            id    = { type = db.Types.INTEGER, primaryKey = true },
            name  = { type = db.Types.STRING },
            score = { type = db.Types.INTEGER }
        }

        local _, bindings, err = QueryBuilder.buildWhere(db.driver, schema, {
            name  = { contains = "bob" },
            score = { gt = 10 }
        })

        assert_true(err == nil, "la construction ne doit pas echouer : " .. tostring(err and err.message))

        local byValue = {}
        for _, b in ipairs(bindings) do byValue[tostring(b.value)] = b.type end

        assert_eq(byValue["%bob%"], db.Types.STRING, "contains doit binder en STRING")
        assert_eq(byValue["10"], db.Types.INTEGER, "gt sur un INTEGER doit rester INTEGER")
    end)
end)
