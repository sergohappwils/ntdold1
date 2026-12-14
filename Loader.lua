--[[
    FNTD / OFNTD — GitHub & Local Auto-Loader
    Places:
      - Lobby  : 112786496955285
      - InGame : 136111221974160

    Setup for GitHub upload:
      Replace YOUR_USERNAME below with your GitHub username/repo raw URL
      (must end with "/"). While placeholder is left as-is or offline,
      Loader automatically falls back to local workspace / cache files.
]]

local DEFAULT_REPO_BASE = "https://raw.githubusercontent.com/sergohappwils/ntdold1/refs/heads/main/"

local ENV = (getgenv and getgenv()) or _G

-- Snapshot invocation origin before any async yield so double runs cannot mask it
local INVOKED_FROM_QUEUE = ENV.__FNTD_FROM_QUEUE
ENV.__FNTD_FROM_QUEUE = nil

-- Prevent concurrent Loader runs in the same Lua VM (check before yielding on Loaded/LocalPlayer)
if ENV.__FNTD_LOADER_BUSY and (os.clock() - (ENV.__FNTD_LOADER_BUSY_AT or 0)) < 90 then
    return
end
ENV.__FNTD_LOADER_BUSY = true
ENV.__FNTD_LOADER_BUSY_AT = os.clock()

local function releaseBusy()
    ENV.__FNTD_LOADER_BUSY = false
end

if not game:IsLoaded() then
    pcall(function()
        game.Loaded:Wait()
    end)
end

local Players = game:GetService("Players")
local HttpService = game:GetService("HttpService")
local StarterGui = game:GetService("StarterGui")

local waitStart = os.clock()
while not Players.LocalPlayer and (os.clock() - waitStart) < 15 do
    task.wait(0.1)
end

local LocalPlayer = Players.LocalPlayer
if not LocalPlayer then
    releaseBusy()
    return
end
local SESSION_KEY = tostring(game.PlaceId) .. ":" .. tostring(game.JobId)

local HUB_DIR = "FNTD_Hub"
local CACHE_DIR = HUB_DIR .. "/cache"
local SETTINGS_FILE = HUB_DIR .. "/loader_settings.json"
local SETTINGS_BAK = HUB_DIR .. "/loader_settings.json.bak"

local LOBBY_PLACES = {
    [112786496955285] = true,
}

local INGAME_PLACES = {
    [136111221974160] = true,
}

local LOCAL_SEARCH_DIRS = {
    "DecompilerHub/fntdscripts/",
    "fntdscripts/",
    "",
}

local function notify(title, text, duration)
    pcall(function()
        StarterGui:SetCore("SendNotification", {
            Title = tostring(title),
            Text = tostring(text),
            Duration = duration or 4,
        })
    end)
end

local function ensureDir(path)
    if not isfolder or not makefolder then
        return false
    end
    local okExists, exists = pcall(isfolder, path)
    if okExists and exists then
        return true
    end
    local okMake = pcall(makefolder, path)
    return okMake
end

local function safeReadFile(path)
    if not isfile or not readfile then
        return nil
    end
    local okExists, exists = pcall(isfile, path)
    if not okExists or not exists then
        return nil
    end
    local okRead, content = pcall(readfile, path)
    if okRead and type(content) == "string" and #content > 0 then
        return content
    end
    return nil
end

local function atomicWriteFile(path, content)
    if not writefile then
        return false
    end
    ensureDir(HUB_DIR)
    ensureDir(CACHE_DIR)

    local tmpPath = path .. ".tmp"
    local okTmp = pcall(writefile, tmpPath, content)
    if okTmp and isfile and readfile then
        local okChk, exists = pcall(isfile, tmpPath)
        if okChk and exists then
            local okRead, verified = pcall(readfile, tmpPath)
            if okRead and verified == content then
                local okMain = pcall(writefile, path, content)
                if delfile then
                    pcall(delfile, tmpPath)
                end
                return okMain
            end
        end
    end

    return pcall(writefile, path, content)
end

local function normalizeRepoBase(raw)
    local str = tostring(raw or ""):gsub("^%s+", ""):gsub("%s+$", "")
    if str == "" then
        return DEFAULT_REPO_BASE
    end
    if str:sub(-1) ~= "/" then
        str = str .. "/"
    end
    return str
end

local function isConfiguredRepo(repoBase)
    return type(repoBase) == "string"
        and repoBase:match("^https?://") ~= nil
        and repoBase:find("YOUR_USERNAME", 1, true) == nil
end

local function readLoaderSettings()
    local defaults = {
        autoExecute = true,
        userUnloaded = false,
        loadDelaySec = 10,
        forcePlace = "",
        repoBase = normalizeRepoBase(ENV.FNTD_REPO_BASE or DEFAULT_REPO_BASE),
    }

    local function decode(path)
        local raw = safeReadFile(path)
        if not raw then
            return nil
        end
        local ok, data = pcall(HttpService.JSONDecode, HttpService, raw)
        if ok and type(data) == "table" then
            return data
        end
        return nil
    end

    local decoded = decode(SETTINGS_FILE) or decode(SETTINGS_BAK)
    if decoded then
        if decoded.autoExecute ~= nil then
            defaults.autoExecute = (decoded.autoExecute == true)
        end
        if decoded.userUnloaded ~= nil then
            defaults.userUnloaded = (decoded.userUnloaded == true)
        end
        if tonumber(decoded.loadDelaySec) then
            defaults.loadDelaySec = math.clamp(math.floor(tonumber(decoded.loadDelaySec) + 0.5), 6, 60)
        end
        if type(decoded.forcePlace) == "string" then
            defaults.forcePlace = decoded.forcePlace
        end
        if type(decoded.repoBase) == "string" and isConfiguredRepo(decoded.repoBase) then
            if not isConfiguredRepo(defaults.repoBase) then
                defaults.repoBase = normalizeRepoBase(decoded.repoBase)
            end
        end
    end

    if isConfiguredRepo(ENV.FNTD_REPO_BASE) then
        defaults.repoBase = normalizeRepoBase(ENV.FNTD_REPO_BASE)
    end

    return defaults
end

local function saveLoaderSettings(settings)
    local payload = {
        autoExecute = (settings.autoExecute == true),
        userUnloaded = (settings.userUnloaded == true),
        loadDelaySec = math.clamp(math.floor((tonumber(settings.loadDelaySec) or 10) + 0.5), 6, 60),
        forcePlace = tostring(settings.forcePlace or ""),
        repoBase = normalizeRepoBase(settings.repoBase),
    }
    local okEnc, encoded = pcall(HttpService.JSONEncode, HttpService, payload)
    if okEnc and type(encoded) == "string" then
        atomicWriteFile(SETTINGS_FILE, encoded)
        atomicWriteFile(SETTINGS_BAK, encoded)
    end
    ENV.__FNTD_AUTO_EXECUTE = payload.autoExecute
    ENV.__FNTD_USER_UNLOADED = payload.userUnloaded
    ENV.FNTD_REPO_BASE = payload.repoBase
end

local settings = readLoaderSettings()

-- Teleport reload gate: respect Auto-Execute checkmark & Unload state across Lobby/InGame
local isQueueCall = (INVOKED_FROM_QUEUE == true or INVOKED_FROM_QUEUE == SESSION_KEY)
if isQueueCall then
    if settings.autoExecute == false or settings.userUnloaded == true then
        releaseBusy()
        return
    end
    if ENV.__FNTD_ACTIVE_DM == game or ENV.__FNTD_CONSUMED_TELEPORT_DM == game then
        releaseBusy()
        return
    end
    ENV.__FNTD_CONSUMED_TELEPORT_DM = game
else
    -- Debounce duplicate immediate launches in the same server (e.g. autoexec + teleport race)
    if ENV.__FNTD_ACTIVE_DM == game and (os.clock() - (ENV.__FNTD_ACTIVE_AT or 0)) < 2 then
        releaseBusy()
        return
    end
    -- Manual execution clears explicit Unload lock, while preserving autoExecute preference
    if settings.userUnloaded then
        settings.userUnloaded = false
        saveLoaderSettings(settings)
    end
end

local function validateScriptSource(src, chunkName)
    if type(src) ~= "string" or #src < 32 then
        return false, "Empty or too short"
    end
    local trimmed = src:gsub("^%s+", "")
    if trimmed:match("^<") then
        return false, "Received HTML/XML instead of Lua"
    end
    local fn, compileErr = loadstring(src, "=" .. tostring(chunkName or "FNTD"))
    if not fn then
        return false, tostring(compileErr or "Syntax error")
    end
    return true, fn
end

local function httpGetText(url)
    local okDirect, directBody = pcall(function()
        return game:HttpGet(url, true)
    end)
    if okDirect and type(directBody) == "string" and #directBody > 0 then
        return directBody
    end

    local reqFn = request or http_request or (syn and syn.request) or (http and http.request)
    if type(reqFn) == "function" then
        local okReq, res = pcall(reqFn, {
            Url = url,
            Method = "GET",
        })
        if okReq and type(res) == "table" and tonumber(res.StatusCode or 200) == 200 then
            if type(res.Body) == "string" and #res.Body > 0 then
                return res.Body
            end
        end
    end

    return nil
end

local function loadScriptFile(fileName, repoBase)
    -- 1. Remote GitHub (if configured)
    if isConfiguredRepo(repoBase) then
        local url = repoBase .. fileName .. "?t=" .. tostring(os.time())
        local body = httpGetText(url)
        if body then
            local okCompile, fnOrErr = validateScriptSource(body, fileName)
            if okCompile then
                atomicWriteFile(CACHE_DIR .. "/" .. fileName, body)
                return fnOrErr, "GitHub"
            end
        end
    end

    -- 2. Local workspace scripts (DecompilerHub/fntdscripts, fntdscripts, root)
    for _, dir in ipairs(LOCAL_SEARCH_DIRS) do
        local localPath = dir .. fileName
        local content = safeReadFile(localPath)
        if content then
            local okCompile, fnOrErr = validateScriptSource(content, fileName)
            if okCompile then
                atomicWriteFile(CACHE_DIR .. "/" .. fileName, content)
                return fnOrErr, "Local (" .. localPath .. ")"
            end
        end
    end

    -- 3. Last-good cached copy
    local cachePath = CACHE_DIR .. "/" .. fileName
    local cached = safeReadFile(cachePath)
    if cached then
        local okCompile, fnOrErr = validateScriptSource(cached, fileName)
        if okCompile then
            return fnOrErr, "Cache"
        end
    end

    return nil, "Not found or invalid syntax: " .. fileName
end

local function detectTargetScript(cfg)
    local forced = tostring(cfg.forcePlace or ""):lower()
    if forced == "lobby" then
        return "Lobby.lua"
    elseif forced == "ingame" or forced == "match" then
        return "InGame.lua"
    end

    if LOBBY_PLACES[game.PlaceId] then
        return "Lobby.lua"
    elseif INGAME_PLACES[game.PlaceId] then
        return "InGame.lua"
    end

    -- Runtime heuristic fallback for event sub-places or updated place IDs
    local ReplicatedStorage = game:GetService("ReplicatedStorage")
    local pg = LocalPlayer and LocalPlayer:FindFirstChildOfClass("PlayerGui")
    local deadline = os.clock() + 10

    repeat
        pg = pg or (LocalPlayer and LocalPlayer:FindFirstChildOfClass("PlayerGui"))
        if workspace:FindFirstChild("Towers")
            or ReplicatedStorage:FindFirstChild("Values")
            or (pg and (pg:FindFirstChild("GameSelection") or pg:FindFirstChild("Placement")))
        then
            return "InGame.lua"
        end
        if workspace:FindFirstChild("Lobby")
            or (pg and (pg:FindFirstChild("Summon") or pg:FindFirstChild("ChristmasSummon") or pg:FindFirstChild("MilitarySummon")))
        then
            return "Lobby.lua"
        end
        task.wait(0.25)
    until os.clock() >= deadline

    return nil
end

local function getQueueTeleportFn()
    return queue_on_teleport
        or (syn and syn.queue_on_teleport)
        or (fluxus and fluxus.queue_on_teleport)
        or queueonteleport
end

local function buildTeleportPayload(repoBase)
    local escapedRepo = tostring(repoBase or DEFAULT_REPO_BASE):gsub("\\", "\\\\"):gsub('"', '\\"')
    return table.concat({
        'task.spawn(function()',
        '    if not game:IsLoaded() then pcall(function() game.Loaded:Wait() end) end',
        '    local Players = game:GetService("Players")',
        '    local HttpService = game:GetService("HttpService")',
        '    local t0 = os.clock()',
        '    while not Players.LocalPlayer and (os.clock() - t0) < 15 do task.wait(0.1) end',
        '    local genv = (getgenv and getgenv()) or _G',
        '    local session = tostring(game.PlaceId) .. ":" .. tostring(game.JobId)',
        '    local function readCfg(p)',
        '        if not isfile or not readfile then return nil end',
        '        local okE, ex = pcall(isfile, p)',
        '        if not okE or not ex then return nil end',
        '        local okR, raw = pcall(readfile, p)',
        '        if not okR or type(raw) ~= "string" then return nil end',
        '        local okJ, dec = pcall(HttpService.JSONDecode, HttpService, raw)',
        '        return (okJ and type(dec) == "table") and dec or nil',
        '    end',
        '    local cfg = readCfg("FNTD_Hub/loader_settings.json") or readCfg("FNTD_Hub/loader_settings.json.bak")',
        '    if cfg and (cfg.autoExecute == false or cfg.userUnloaded == true) then return end',
        '    if genv.__FNTD_ACTIVE_DM == game or genv.__FNTD_CONSUMED_TELEPORT_DM == game or genv.__FNTD_TELEPORT_CLAIMED_DM == game then return end',
        '    genv.__FNTD_TELEPORT_CLAIMED_DM = game',
        '    genv.__FNTD_FROM_QUEUE = true',
        '    local repo = (cfg and type(cfg.repoBase) == "string" and cfg.repoBase) or "' .. escapedRepo .. '"',
        '    local src',
        '    local localPaths = { "DecompilerHub/fntdscripts/Loader.lua", "fntdscripts/Loader.lua", "Loader.lua", "FNTD_Hub/cache/Loader.lua" }',
        '    if repo:match("^https?://") and not repo:find("YOUR_USERNAME", 1, true) then',
        '        local okH, body = pcall(function() return game:HttpGet(repo .. "Loader.lua?t=" .. tostring(os.time()), true) end)',
        '        if okH and type(body) == "string" and #body > 32 and not body:match("^%s*<") then src = body end',
        '    end',
        '    if not src and isfile and readfile then',
        '        for _, p in ipairs(localPaths) do',
        '            local okE, ex = pcall(isfile, p)',
        '            if okE and ex then',
        '                local okR, raw = pcall(readfile, p)',
        '                if okR and type(raw) == "string" and #raw > 32 then src = raw break end',
        '            end',
        '        end',
        '    end',
        '    if src then',
        '        local fn = loadstring(src, "=FNTD_Loader_TP")',
        '        if fn then fn() end',
        '    end',
        'end)',
    }, "\n")
end

local function armTeleportReload(repoBase)
    local qFn = getQueueTeleportFn()
    if type(qFn) ~= "function" then
        return false
    end
    local curCfg = readLoaderSettings()
    if curCfg.autoExecute == false or curCfg.userUnloaded == true then
        return false
    end
    if ENV.__FNTD_TELEPORT_ARMED_DM == game then
        return true
    end
    ENV.__FNTD_TELEPORT_ARMED_DM = game
    ENV.__FNTD_TELEPORT_ARMED_JOB = SESSION_KEY
    pcall(qFn, buildTeleportPayload(repoBase))
    return true
end

local okRun, errRun = pcall(function()
    -- Cache local Loader.lua if running locally so teleport always has a cache copy too
    for _, dir in ipairs(LOCAL_SEARCH_DIRS) do
        local localLoader = safeReadFile(dir .. "Loader.lua")
        if localLoader and validateScriptSource(localLoader, "Loader.lua") then
            atomicWriteFile(CACHE_DIR .. "/Loader.lua", localLoader)
            break
        end
    end

    saveLoaderSettings(settings)

    -- Wait before resolving & loading target UI/macros so slow game/client replication finishes cleanly
    if ENV.__FNTD_LOADER_WAITED_DM ~= game and not (ENV.FNTD_Lobby or ENV.FNTD_InGame) then
        local waitSec = math.clamp(math.floor((tonumber(settings.loadDelaySec) or 10) + 0.5), 6, 60)
        notify("FNTD Loader", "Waiting " .. tostring(waitSec) .. "s for game to finish loading...", 3)
        task.wait(waitSec)
        ENV.__FNTD_LOADER_WAITED_DM = game
        ENV.__FNTD_LOADER_BUSY_AT = os.clock()
    end

    local targetFile = detectTargetScript(settings)
    if not targetFile then
        notify("FNTD Loader", "Unsupported place (" .. tostring(game.PlaceId) .. ")", 5)
        return
    end

    local fn, sourceLabel = loadScriptFile(targetFile, settings.repoBase)
    if not fn then
        notify("FNTD Loader", tostring(sourceLabel), 6)
        return
    end

    ENV.__FNTD_ACTIVE_JOB = SESSION_KEY
    ENV.__FNTD_ACTIVE_DM = game
    ENV.__FNTD_ACTIVE_AT = os.clock()
    ENV.__FNTD_LOADER_ARMED = true

    if settings.autoExecute then
        armTeleportReload(settings.repoBase)
    end

    notify("FNTD Loader", "Loaded " .. targetFile .. " via " .. tostring(sourceLabel), 3)
    fn()
end)

releaseBusy()

if not okRun then
    notify("FNTD Loader Error", tostring(errRun), 6)
end
