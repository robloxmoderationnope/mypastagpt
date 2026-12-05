-- ReanimateAlignEngine GitHub loader
-- Replace OWNER/REPOSITORY with your GitHub username and repository.
-- Change BRANCH if you publish from a branch other than main.

local REPOSITORY = "OWNER/REPOSITORY"
local BRANCH = "main"
local FILE = "ReanimateAlignEngine.lua"

local URL = string.format(
    "https://raw.githubusercontent.com/%s/%s/%s",
    REPOSITORY,
    BRANCH,
    FILE
)

local ok, source = pcall(function()
    return game:HttpGet(URL)
end)

if not ok or type(source) ~= "string" or #source == 0 then
    error("[ReanimateAlignEngine] Download failed: " .. tostring(source))
end

local chunk, compileError = loadstring(source)
if not chunk then
    error("[ReanimateAlignEngine] Compile failed: " .. tostring(compileError))
end

local executed, engine = pcall(chunk)
if not executed then
    error("[ReanimateAlignEngine] Runtime error: " .. tostring(engine))
end

if type(engine) ~= "table" then
    error("[ReanimateAlignEngine] Module did not return an engine table")
end

-- Module auto-starts by default; this call is idempotent.
local started, startError = engine:Start()
if not started then
    error("[ReanimateAlignEngine] Start failed: " .. tostring(startError))
end

return engine
