-- SpectrumDB -- LuaJIT harness for the GLua test suite.
--
-- GMod runs LuaJIT 2.0.4 (Lua 5.1 semantics); the Bun/Wasmoon runner in tests/
-- runs Lua 5.4. Executing the same spec on LuaJIT catches 5.1-vs-5.4 drift
-- (goto/labels, integer division, table.unpack, string escapes) that Wasmoon
-- happily accepts but GMod would reject.
--
--   luajit tools/glua_runner.lua <repo-root>

local root = ... or "."
local failed = false

function readProjectFile(relativePath)
    local handle = io.open(root .. "/" .. relativePath, "rb")
    if not handle then error("File not found: " .. relativePath) end
    local contents = handle:read("*a")
    handle:close()
    return contents
end

function testFailed(message)
    io.stderr:write("[TEST FAILED] " .. tostring(message) .. "\n")
    failed = true
end

local spec = assert(loadfile(root .. "/tests/spectrumdb_spec.lua"))
local ok, err = pcall(spec)
if not ok then
    io.stderr:write("[LUA ERROR] " .. tostring(err) .. "\n")
    failed = true
end

if failed then
    io.stderr:write("Some tests failed (LuaJIT).\n")
    os.exit(1)
end

print("All tests passed successfully (LuaJIT " .. (jit and jit.version or "?") .. ").")
