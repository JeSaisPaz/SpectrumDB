--[[
     _______________________________________________________
    /                                                       \
   |   ___________________________________________________   |
   |  |                                                   |  |
   |  |   ___               _                             |  |
   |  |  / __|_ __  ___  __| |_ _ _ _  _ _ __             |  |
   |  |  \__ \ '_ \/ -_)/ _|  _| '_| || | '  \            |  |
   |  |  |___/ .__/\___|\__|\__|_|  \_,_|_|_|_|  ___      |  |
   |  |      |_|                                |   \     |  |
   |  |                                         | D  |    |  |
   |  |     ==========================*         | B  |    |  |
   |  |    (White Light)              | \       |___/     |  |
   |  |                               |  \___             |  |
   |  |                               |      \_______     |  |
   |  |                                \  RED        \    |  |
   |  |                                 \  ORANGE     \   |  |
   |  |                                  \  YELLOW     \  |  |
   |  |                                   \  GREEN      \ |  |
   |  |                                    \  BLUE      / |  |
   |  |                                     \ INDIGO   /  |  |
   |  |                                      \ VIOLET /   |  |
   |  |                                       '------'    |  |
   |  |                                                   |  |
   |  |___________________________________________________|  |
   \________________________________________________________/
--]]

if SERVER then
    -- Load core architecture
    local Database = include("spectrumdb/database.lua")
    
    -- Load and register drivers globally under the Database class
    Database.Drivers.SQLite = include("spectrumdb/driver_sqlite.lua")
    Database.Drivers.MySQLOO = include("spectrumdb/driver_mysqloo.lua")
    Database.Drivers.TMySQL4 = include("spectrumdb/driver_tmysql4.lua")
    
    -- Expose SpectrumDB globally for instantiation
    SpectrumDB = Database
    
    -- Global Shim for Backward Compatibility (Zero-Config SQLite)
    SpectrumDB.Models = {}
    local defaultGlobalInstance = nil

    local originalDefineModel = SpectrumDB.defineModel
    function SpectrumDB.defineModel(selfOrName, modelNameOrSchema, maybeSchema)
        if type(selfOrName) == "string" or selfOrName == SpectrumDB then
            local name = type(selfOrName) == "string" and selfOrName or modelNameOrSchema
            local schema = type(selfOrName) == "string" and modelNameOrSchema or maybeSchema
            
            if not defaultGlobalInstance then
                defaultGlobalInstance = SpectrumDB.new({ driver = "sqlite", _isGlobalShim = true })
                defaultGlobalInstance.models = SpectrumDB.Models
            end
            return defaultGlobalInstance:defineModel(name, schema)
        else
            return originalDefineModel(selfOrName, modelNameOrSchema, maybeSchema)
        end
    end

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

    if MsgC and Color then
        local c_cyan   = Color(0, 255, 255)
        local c_white  = Color(255, 255, 255)
        local c_red    = Color(255, 0, 0)
        local c_orange = Color(255, 127, 0)
        local c_yellow = Color(255, 255, 0)
        local c_green  = Color(0, 255, 0)
        local c_blue   = Color(0, 191, 255)
        local c_purple = Color(186, 85, 211)

        MsgC(c_cyan, "\n  ___               _                            \n")
        MsgC(c_cyan, "  / __|_ __  ___  __| |_ _ _ _  _ _ __            \n")
        MsgC(c_cyan, "  \\__ \\ '_ \\/ -_)/ _|  _| '_| || | '  \\  ___      \n")
        MsgC(c_cyan, "  |___/ .__/\\___|\\__|\\__|_|  \\_,_|_|_|_| |   \\     \n")
        MsgC(c_cyan, "      |_|                                | D |    \n")
        MsgC(c_white, "     ==========================*") MsgC(c_cyan, "         | B |    \n")
        MsgC(c_white, "    (White Light)              | \\") MsgC(c_cyan, "       |___/     \n")
        MsgC(c_white, "                               |  \\___            \n")
        MsgC(c_white, "                               |      \\_______    \n")
        MsgC(c_red, "                                \\  RED        \\   \n")
        MsgC(c_orange, "                                 \\  ORANGE     \\  \n")
        MsgC(c_yellow, "                                  \\  YELLOW     \\ \n")
        MsgC(c_green, "                                   \\  GREEN      \\\n")
        MsgC(c_blue, "                                    \\  BLUE      /\n")
        MsgC(c_purple, "                                     \\ VIOLET   / \n")
        MsgC(c_purple, "                                      '--------'  \n\n")
        MsgC(c_cyan, "[SpectrumDB] Loaded successfully (Database ORM initialized).\n\n")
    else
        print("[SpectrumDB] Loaded successfully (Database ORM initialized).")
    end
end
