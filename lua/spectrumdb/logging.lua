local Logger = {}
Logger.__index = Logger

local LEVELS = {
    TRACE = 1,
    DEBUG = 2,
    INFO = 3,
    WARN = 4,
    ERROR = 5
}

-- Server console output goes through MsgC, not print(): print() stringifies and
-- flattens everything to white, while MsgC is GLua's coloured console writer and
-- is what server operators expect from an addon's log lines.
local COLOR_PREFIX = Color(0, 255, 255)
local COLOR_MESSAGE = Color(220, 220, 220)
local COLOR_TRACEBACK = Color(150, 150, 150)

local LEVEL_COLORS = {
    TRACE = Color(130, 130, 130),
    DEBUG = Color(120, 180, 255),
    INFO = Color(255, 255, 255),
    WARN = Color(255, 190, 0),
    ERROR = Color(255, 80, 80)
}

function Logger.new(config)
    local instance = setmetatable({}, Logger)
    config = config or {}
    instance.level = config.logLevel and LEVELS[string.upper(config.logLevel)] or LEVELS.INFO
    instance.customLogger = config.logger
    return instance
end

function Logger:log(level, levelName, message, traceback)
    if self.level > level then return end

    local sink = self.customLogger and self.customLogger[string.lower(levelName)]
    if isfunction(sink) then
        sink(message, traceback)
        return
    end

    MsgC(
        COLOR_PREFIX, "[SpectrumDB] ",
        LEVEL_COLORS[levelName] or COLOR_MESSAGE, "[" .. levelName .. "] ",
        COLOR_MESSAGE, tostring(message), "\n"
    )

    if traceback then
        MsgC(COLOR_TRACEBACK, tostring(traceback), "\n")
    end
end

function Logger:trace(message) self:log(LEVELS.TRACE, "TRACE", message) end
function Logger:debug(message) self:log(LEVELS.DEBUG, "DEBUG", message) end
function Logger:info(message) self:log(LEVELS.INFO, "INFO", message) end
function Logger:warn(message) self:log(LEVELS.WARN, "WARN", message) end
function Logger:error(message, traceback) self:log(LEVELS.ERROR, "ERROR", message, traceback) end

return Logger
