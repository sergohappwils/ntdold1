--[[
    FNTD / OFNTD — In-Game Match & Macro Hub
    PlaceId: 136111221974160
    Features:
      - Auto Vote: Maps 1..5, Endless (99), Summer (199), Military (299), Christmas (49 / 49_2)
                   Nights/Acts 1..7, Difficulties Easy (1) .. Nightmare/Chaos (5)
      - Optional Auto Modifier Vote
      - Auto GameSpeed Toggle (1x / 1.5x / 2x / 3x with pass-limit guard)
      - Auto Wave Skip with Hold/No-Skip Wave Filter
      - Auto Match End: Play Again / Return to Lobby + Delay (incl. Endless Leave fallback)
      - Macro Recorder & Player:
          * Place / Upgrade / Target Priority / Sell / Sell-Timed-Only Timing Modes
          * Deterministic TowerArea + Hitbox Overlap Solver (concentric rings + TowerArea scan, ZERO jiggle)
          * Official StopSettings + SummonTower handshake & Upgrade/Sell/Target remotes
          * Step Viewer & Saved JSON Macro Files + Per-Map Auto-Load
      - Shared Auto-Execute on ServerHop Checkmark (synced with Loader & Lobby)
      - Anti-Double-Load Singleton + Safe Single-Install Hook + Clean Unload + Anti-AFK
]]

local ENV = (getgenv and getgenv()) or _G

if not game:IsLoaded() then
    pcall(function()
        game.Loaded:Wait()
    end)
end

local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local HttpService = game:GetService("HttpService")
local UserInputService = game:GetService("UserInputService")
local PathfindingService = game:GetService("PathfindingService")
local VirtualUser = game:GetService("VirtualUser")
local StarterGui = game:GetService("StarterGui")

local waitStart = os.clock()
while not Players.LocalPlayer and (os.clock() - waitStart) < 15 do
    task.wait(0.1)
end

local LocalPlayer = Players.LocalPlayer
if not LocalPlayer then
    return
end

local SESSION_KEY = tostring(game.PlaceId) .. ":" .. tostring(game.JobId)

-- Tear down previous InGame instance cleanly on re-execute
local HAD_PREV_INGAME = (ENV.FNTD_InGame ~= nil)
if ENV.FNTD_InGame and type(ENV.FNTD_InGame.Unload) == "function" then
    pcall(ENV.FNTD_InGame.Unload, ENV.FNTD_InGame, { fromReload = true })
end

ENV.__FNTD_INGAME_SEQ = (ENV.__FNTD_INGAME_SEQ or 0) + 1
local MY_SEQ = ENV.__FNTD_INGAME_SEQ
ENV.__FNTD_ACTIVE_JOB = SESSION_KEY
ENV.__FNTD_ACTIVE_DM = game
ENV.__FNTD_ACTIVE_AT = os.clock()

local HUB_DIR = "FNTD_Hub"
local MACRO_DIR = HUB_DIR .. "/Macros"
local LOADER_SETTINGS_FILE = HUB_DIR .. "/loader_settings.json"
local LOADER_SETTINGS_BAK = HUB_DIR .. "/loader_settings.json.bak"
local INGAME_SETTINGS_FILE = HUB_DIR .. "/ingame_settings.json"
local INGAME_SETTINGS_BAK = HUB_DIR .. "/ingame_settings.json.bak"
local GUI_NAME = "FNTD_InGame_Hub"
local DEFAULT_REPO_BASE = "https://raw.githubusercontent.com/sergohappwils/ntdold1/refs/heads/main/"

local Hub = {
    Alive = true,
    Minimized = false,
    ActiveTab = "Macro",
    MatchEnded = false,
    MatchEndActed = false,
    LastMatchEndActionAt = 0,
    MatchStartTime = nil,
    VotedRound = false,
    LastVoteLogAt = 0,
    LastVoteSignature = nil,
    SpeedCheckedRound = false,
    AutoPlayAttemptedRound = false,
    LastSkipVoteId = nil,
    LastSkipAttemptWave = nil,
    LastSkipAttemptAt = 0,
    ModifierVotedPrompt = false,
    Recording = false,
    Playing = false,
    PlayToken = 0,
    CurrentStepIndex = 0,
    NextUnitId = 1,
    LoadedMacroName = "default",
    MacroSteps = {},
    ModelToUnitId = {},
    UnitIdToModel = {},
    SkippedUnits = {},
    PendingHookPlace = nil,
    PendingHookSell = {},
    BoundRemotes = {},
    Connections = {},
    TowerConns = {},
    Threads = {},
    DestroyTargets = {},
    Logs = {},
}
ENV.FNTD_InGame = Hub

local function isAlive()
    return Hub.Alive and ENV.__FNTD_INGAME_SEQ == MY_SEQ
end

local function trackConn(conn)
    if conn then
        table.insert(Hub.Connections, conn)
    end
    return conn
end

local function trackTowerConn(conn)
    if conn then
        table.insert(Hub.TowerConns, conn)
    end
    return conn
end

local function spawnTracked(fn)
    local co = task.spawn(fn)
    table.insert(Hub.Threads, co)
    return co
end

-- Filesystem & JSON Helpers
local function ensureDir(path)
    if not isfolder or not makefolder then
        return false
    end
    local okE, ex = pcall(isfolder, path)
    if okE and ex then
        return true
    end
    return pcall(makefolder, path)
end

local function safeReadFile(path)
    if not isfile or not readfile then
        return nil
    end
    local okE, ex = pcall(isfile, path)
    if not okE or not ex then
        return nil
    end
    local okR, data = pcall(readfile, path)
    if okR and type(data) == "string" and #data > 0 then
        return data
    end
    return nil
end

local function atomicWriteFile(path, content)
    if not writefile then
        return false
    end
    ensureDir(HUB_DIR)
    ensureDir(MACRO_DIR)
    local tmp = path .. ".tmp"
    local okTmp = pcall(writefile, tmp, content)
    if okTmp and isfile and readfile then
        local okE, ex = pcall(isfile, tmp)
        if okE and ex then
            local okR, ver = pcall(readfile, tmp)
            if okR and ver == content then
                local okW = pcall(writefile, path, content)
                if delfile then
                    pcall(delfile, tmp)
                end
                return okW
            end
        end
    end
    return pcall(writefile, path, content)
end

local function readJsonWithBackup(primary, backup)
    for _, p in ipairs({ primary, backup }) do
        local raw = safeReadFile(p)
        if raw then
            local ok, decoded = pcall(HttpService.JSONDecode, HttpService, raw)
            if ok and type(decoded) == "table" then
                return decoded
            end
        end
    end
    return nil
end

local function writeJsonWithBackup(primary, backup, tbl)
    local ok, encoded = pcall(HttpService.JSONEncode, HttpService, tbl)
    if not ok or type(encoded) ~= "string" then
        return false
    end
    atomicWriteFile(primary, encoded)
    atomicWriteFile(backup, encoded)
    return true
end

-- Shared Loader Settings (synced with Loader & Lobby)
local function readLoaderSettings()
    local d = readJsonWithBackup(LOADER_SETTINGS_FILE, LOADER_SETTINGS_BAK) or {}
    local rawRepo = (type(d.repoBase) == "string" and d.repoBase ~= "" and not d.repoBase:find("YOUR_USERNAME", 1, true)) and d.repoBase
        or ((type(ENV.FNTD_REPO_BASE) == "string" and ENV.FNTD_REPO_BASE ~= "" and not ENV.FNTD_REPO_BASE:find("YOUR_USERNAME", 1, true)) and ENV.FNTD_REPO_BASE or DEFAULT_REPO_BASE)
    return {
        autoExecute = (d.autoExecute ~= false),
        userUnloaded = (d.userUnloaded == true),
        loadDelaySec = math.clamp(math.floor((tonumber(d.loadDelaySec) or 10) + 0.5), 6, 60),
        forcePlace = type(d.forcePlace) == "string" and d.forcePlace or "",
        repoBase = rawRepo,
    }
end

local function saveLoaderSettings(cfg)
    local payload = {
        autoExecute = (cfg.autoExecute == true),
        userUnloaded = (cfg.userUnloaded == true),
        loadDelaySec = math.clamp(math.floor((tonumber(cfg.loadDelaySec) or 10) + 0.5), 6, 60),
        forcePlace = tostring(cfg.forcePlace or ""),
        repoBase = tostring(cfg.repoBase or DEFAULT_REPO_BASE),
    }
    ENV.__FNTD_AUTO_EXECUTE = payload.autoExecute
    ENV.__FNTD_USER_UNLOADED = payload.userUnloaded
    writeJsonWithBackup(LOADER_SETTINGS_FILE, LOADER_SETTINGS_BAK, payload)
end

local function getQueueTeleportFn()
    return queue_on_teleport
        or (syn and syn.queue_on_teleport)
        or (fluxus and fluxus.queue_on_teleport)
        or queueonteleport
end

local function armTeleportReloadIfEnabled()
    local loaderCfg = readLoaderSettings()
    if loaderCfg.autoExecute ~= true or loaderCfg.userUnloaded == true then
        return false
    end
    local qFn = getQueueTeleportFn()
    if type(qFn) ~= "function" then
        return false
    end
    if ENV.__FNTD_TELEPORT_ARMED_DM == game then
        return true
    end
    ENV.__FNTD_TELEPORT_ARMED_DM = game
    ENV.__FNTD_TELEPORT_ARMED_JOB = SESSION_KEY
    local escapedRepo = tostring(loaderCfg.repoBase or DEFAULT_REPO_BASE):gsub("\\", "\\\\"):gsub('"', '\\"')
    local payload = table.concat({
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
        '    genv.__FNTD_FROM_QUEUE = session',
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
    pcall(qFn, payload)
    return true
end

local initialLoaderCfg = readLoaderSettings()
if initialLoaderCfg.userUnloaded then
    initialLoaderCfg.userUnloaded = false
    saveLoaderSettings(initialLoaderCfg)
end
if initialLoaderCfg.autoExecute then
    armTeleportReloadIfEnabled()
end
if ENV.__FNTD_LOADER_WAITED_DM ~= game and not HAD_PREV_INGAME then
    local waitSec = math.clamp(math.floor((tonumber(initialLoaderCfg.loadDelaySec) or 10) + 0.5), 6, 60)
    pcall(function()
        StarterGui:SetCore("SendNotification", {
            Title = "FNTD Match Hub",
            Text = "Waiting " .. tostring(waitSec) .. "s for game to finish loading...",
            Duration = 3,
        })
    end)
    task.wait(waitSec)
    ENV.__FNTD_LOADER_WAITED_DM = game
end

-- Map / Difficulty / Timing Metadata (matching FNTD GameSelection & Upgrades)
local TIMING_MODES = {
    "Wave + Cash (Sell Timed)",
    "Wave + Cash (Fast)",
    "Exact (Wave + Time)",
    "Cash Only (Fast)",
}

local UNIT_MATCH_MODES = {
    "Name -> Slot Fallback",
    "Same Unit Name",
    "Hotbar Slot Only",
}

local SPEED_OPTIONS = { "Off", "1x", "1.5x", "2x", "3x" }
local SPEED_TO_NUM = { ["1x"] = 1, ["1.5x"] = 1.5, ["2x"] = 2, ["3x"] = 3 }
local NUM_TO_SPEED = { [1] = "1x", [1.5] = "1.5x", [2] = "2x", [3] = "3x" }

-- Persistent InGame Config
local Config = {
    AutoVote = false,
    MapKey = "1",
    NightNum = 1,
    DiffIdx = 1,
    AutoModifier = "Off",
    PreferredModifier = "First Available",
    TargetSpeed = "Off",
    AutoSkip = false,
    HoldWavesText = "",
    AfterMatch = "Play Again",
    EndDelaySec = 1.5,
    TimingMode = "Wave + Cash (Sell Timed)",
    AutoPlayMacro = false,
    AutoWalkOnStart = true,
    UnitMatchMode = "Name -> Slot Fallback",
    SkipMissingUnits = true,
    AllowPlacementFallbacks = false,
    AutoLoadByMap = false,
    LastMacroName = "default",
    AntiAFK = true,
    WindowX = nil,
    WindowY = nil,
}

local function loadInGameConfig()
    local s = readJsonWithBackup(INGAME_SETTINGS_FILE, INGAME_SETTINGS_BAK)
    if not s then
        return
    end
    local boolKeys = { "AutoVote", "AutoSkip", "AutoPlayMacro", "AutoWalkOnStart", "SkipMissingUnits", "AllowPlacementFallbacks", "AutoLoadByMap", "AntiAFK" }
    for _, k in ipairs(boolKeys) do
        if s[k] ~= nil then
            Config[k] = (s[k] == true)
        end
    end
    if type(s.MapKey) == "string" and s.MapKey ~= "" then
        Config.MapKey = s.MapKey
    end
    if type(s.NightNum) == "number" then
        Config.NightNum = math.clamp(math.floor(s.NightNum), 1, 7)
    end
    if type(s.DiffIdx) == "number" then
        Config.DiffIdx = math.clamp(math.floor(s.DiffIdx), 1, 5)
    end
    if type(s.AutoModifier) == "string" then
        Config.AutoModifier = s.AutoModifier
    end
    if type(s.PreferredModifier) == "string" then
        Config.PreferredModifier = s.PreferredModifier
    end
    if type(s.TargetSpeed) == "string" and (s.TargetSpeed == "Off" or SPEED_TO_NUM[s.TargetSpeed]) then
        Config.TargetSpeed = s.TargetSpeed
    end
    if type(s.HoldWavesText) == "string" then
        Config.HoldWavesText = s.HoldWavesText
    end
    if s.AfterMatch == "Play Again" or s.AfterMatch == "Return to Lobby" or s.AfterMatch == "Off" then
        Config.AfterMatch = s.AfterMatch
    end
    if type(s.EndDelaySec) == "number" then
        Config.EndDelaySec = math.clamp(s.EndDelaySec, 0.5, 10.0)
    end
    if type(s.TimingMode) == "string" and table.find(TIMING_MODES, s.TimingMode) then
        Config.TimingMode = s.TimingMode
    end
    if type(s.UnitMatchMode) == "string" and table.find(UNIT_MATCH_MODES, s.UnitMatchMode) then
        Config.UnitMatchMode = s.UnitMatchMode
    end
    if type(s.LastMacroName) == "string" and s.LastMacroName ~= "" then
        Config.LastMacroName = s.LastMacroName
    end
    if type(s.WindowX) == "number" and type(s.WindowY) == "number" then
        Config.WindowX = s.WindowX
        Config.WindowY = s.WindowY
    end
end

local function saveInGameConfig()
    writeJsonWithBackup(INGAME_SETTINGS_FILE, INGAME_SETTINGS_BAK, Config)
end

loadInGameConfig()
Hub.LoadedMacroName = Config.LastMacroName

-- Game Modules & Remotes Lookup (matching decompiled OFNTD)
local function safeRequire(inst)
    if not inst then
        return nil
    end
    local ok, mod = pcall(require, inst)
    if ok then
        return mod
    end
    return nil
end

local TowersModule, EnchantsModule, ModifiersModule, MiscModule, FormatterModule
local VoteRemote, ModifiersRemote, SkipWaveRemote, CompletedRemote, PlayAgainRemote, LeaveRemote
local SummonTowerRemote, UpgradeRemote, TargetRemote, SellRemote
local StopSettingsRemote, GameSpeedRemote, UnitManagerRemote

local function resolveGameDeps(maxWaitSec)
    local deadline = os.clock() + (tonumber(maxWaitSec) or 0)
    while true do
        local ConfigsFolder = ReplicatedStorage:FindFirstChild("Configs")
        local ModulesFolder = ReplicatedStorage:FindFirstChild("Modules")
        local LibsFolder = ReplicatedStorage:FindFirstChild("Libs")
        local RemotesFolder = ReplicatedStorage:FindFirstChild("Remotes")

        if not TowersModule and ConfigsFolder then
            TowersModule = safeRequire(ConfigsFolder:FindFirstChild("Towers"))
        end
        if not EnchantsModule and ConfigsFolder then
            EnchantsModule = safeRequire(ConfigsFolder:FindFirstChild("Enchants"))
        end
        if not ModifiersModule and ConfigsFolder then
            ModifiersModule = safeRequire(ConfigsFolder:FindFirstChild("Modifiers"))
        end
        if not MiscModule and ConfigsFolder then
            MiscModule = safeRequire(ConfigsFolder:FindFirstChild("Misc"))
        end
        if not FormatterModule and ModulesFolder then
            FormatterModule = safeRequire(ModulesFolder:FindFirstChild("Misc") and ModulesFolder.Misc:FindFirstChild("Formatter"))
        end

        if RemotesFolder then
            local MainRemotes = RemotesFolder:FindFirstChild("Main")
            local TowersRemotes = RemotesFolder:FindFirstChild("Towers")
            local MiscRemotes = RemotesFolder:FindFirstChild("Misc")

            if MainRemotes then
                VoteRemote = VoteRemote or MainRemotes:FindFirstChild("Vote")
                ModifiersRemote = ModifiersRemote or MainRemotes:FindFirstChild("Modifiers")
                SkipWaveRemote = SkipWaveRemote or MainRemotes:FindFirstChild("SkipWave")
                CompletedRemote = CompletedRemote or MainRemotes:FindFirstChild("Completed")
                local PlayAgainObj = MainRemotes:FindFirstChild("PlayAgain")
                PlayAgainRemote = PlayAgainRemote or (PlayAgainObj and (PlayAgainObj:FindFirstChild("Event") or (PlayAgainObj:IsA("RemoteEvent") and PlayAgainObj)))
                LeaveRemote = LeaveRemote or MainRemotes:FindFirstChild("Leave")
            end

            if TowersRemotes then
                SummonTowerRemote = SummonTowerRemote or TowersRemotes:FindFirstChild("SummonTower")
                UpgradeRemote = UpgradeRemote or TowersRemotes:FindFirstChild("Upgrade")
                TargetRemote = TargetRemote or TowersRemotes:FindFirstChild("Target")
                SellRemote = SellRemote or TowersRemotes:FindFirstChild("Sell")
            end

            if MiscRemotes then
                StopSettingsRemote = StopSettingsRemote or MiscRemotes:FindFirstChild("StopSettings")
                GameSpeedRemote = GameSpeedRemote or MiscRemotes:FindFirstChild("GameSpeed")
                UnitManagerRemote = UnitManagerRemote or MiscRemotes:FindFirstChild("UnitManager")
                Hub.MaxPlacementRemote = Hub.MaxPlacementRemote or MiscRemotes:FindFirstChild("MaxPlacement")
            end
        end

        if (VoteRemote and CompletedRemote and PlayAgainRemote and SkipWaveRemote) or os.clock() >= deadline then
            break
        end
        task.wait(0.2)
    end
end

resolveGameDeps(8)

local ValuesFolder = ReplicatedStorage:FindFirstChild("Values")

-- Pre-allocated RaycastParams & solver tables (never reallocated per candidate)
local placementRayParams = RaycastParams.new()
placementRayParams.FilterType = Enum.RaycastFilterType.Exclude
local excludeTemp = {}
local occupiedTemp = {}
local areaPartsTemp = {}

-- Dynamic State Readers (no permanent caching of Character/Values)
local function getPlayerMoney()
    local mVal = LocalPlayer:FindFirstChild("Money")
    if mVal and (mVal:IsA("NumberValue") or mVal:IsA("IntValue")) then
        return tonumber(mVal.Value) or 0
    end
    return 0
end

local function getValuesFolder()
    if not ValuesFolder or not ValuesFolder.Parent then
        ValuesFolder = ReplicatedStorage:FindFirstChild("Values")
    end
    return ValuesFolder
end

local function getCurrentWave()
    local vf = getValuesFolder()
    local w = vf and vf:FindFirstChild("Wave")
    return w and (tonumber(w.Value) or 0) or 0
end

local function getTotalWavesText()
    local vf = getValuesFolder()
    local tw = vf and vf:FindFirstChild("TotalWaves")
    if not tw then
        return "?"
    end
    return tostring(tw.Value)
end

local function isEndlessMatch()
    local vf = getValuesFolder()
    local eVal = vf and vf:FindFirstChild("Endless")
    if eVal and eVal:IsA("BoolValue") and eVal.Value then
        return true
    end
    return getTotalWavesText() == "∞"
end

local function isModeLoaded()
    local vf = getValuesFolder()
    return vf ~= nil and vf:GetAttribute("ModeLoaded") == true
end

local function isBossRushActive()
    local vf = getValuesFolder()
    local br = vf and vf:FindFirstChild("BossRushTime")
    return br ~= nil and (tonumber(br.Value) or -1) >= 0
end

local function isMatchActive()
    if Hub.MatchEnded then
        return false
    end
    local curWave = getCurrentWave()
    local bossActive = isBossRushActive()
    local pg = LocalPlayer:FindFirstChildOfClass("PlayerGui")
    local gs = pg and pg:FindFirstChild("GameSelection")
    if gs and gs:IsA("ScreenGui") and gs.Enabled == true and curWave == 0 and not bossActive then
        return false
    end
    return curWave >= 1 or bossActive
end

local function getMatchElapsed()
    if not Hub.MatchStartTime then
        return 0
    end
    return math.max(0, os.clock() - Hub.MatchStartTime)
end

local function getCurrentSpeedNum()
    local vf = getValuesFolder()
    local gsVal = vf and vf:FindFirstChild("GameSpeed")
    if gsVal and (gsVal:IsA("NumberValue") or gsVal:IsA("IntValue")) then
        local v = tonumber(gsVal.Value)
        if v and v > 0 then
            return v
        end
    end
    local pg = LocalPlayer:FindFirstChildOfClass("PlayerGui")
    local top = pg and pg:FindFirstChild("Top")
    local spd = top and top:FindFirstChild("Speed")
    local btn = spd and spd:FindFirstChild("ImageButton")
    local lbl = btn and btn:FindFirstChild("TextLabel")
    if lbl and lbl:IsA("TextLabel") then
        local txt = tostring(lbl.Text)
        for num, label in pairs(NUM_TO_SPEED) do
            if txt == label then
                return num
            end
        end
        local parsed = tonumber((txt:gsub("x$", "")))
        if parsed then
            return parsed
        end
    end
    return Hub.LastObservedSpeed or 1
end

local function getSpeedLabel()
    local pg = LocalPlayer:FindFirstChildOfClass("PlayerGui")
    local top = pg and pg:FindFirstChild("Top")
    local spd = top and top:FindFirstChild("Speed")
    local btn = spd and spd:FindFirstChild("ImageButton")
    local lbl = btn and btn:FindFirstChild("TextLabel")
    if lbl and lbl:IsA("TextLabel") and lbl.Text ~= "" then
        return lbl.Text
    end
    return NUM_TO_SPEED[Hub.LastObservedSpeed or 1] or "1x"
end

local function formatCash(n)
    local num = math.floor(tonumber(n) or 0)
    if num >= 1e6 then
        return string.format("%.2fM", num / 1e6)
    elseif num >= 1e4 then
        return string.format("%.1fK", num / 1e3)
    end
    return tostring(num)
end

local function parseCostValue(raw)
    if type(raw) == "number" then
        return raw
    end
    if type(raw) == "string" then
        if FormatterModule and type(FormatterModule.FormatToNumber) == "function" then
            local ok, num = pcall(FormatterModule.FormatToNumber, raw)
            if ok and type(num) == "number" then
                return num
            end
        end
        local clean = raw:gsub(",", ""):gsub("%$", ""):gsub("^%s+", ""):gsub("%s+$", "")
        local n, suffix = clean:match("^([%d%.]+)%s*([KMBT]?)$")
        local base = tonumber(n)
        if base then
            local mult = ({ K = 1e3, M = 1e6, B = 1e9, T = 1e12 })[suffix or ""] or 1
            return math.floor(base * mult + 0.5)
        end
    end
    return 0
end

local function getTowerDef(towerName)
    return TowersModule and TowersModule.Towers and TowersModule.Towers[towerName]
end

local function getPlaceCost(towerName)
    local def = getTowerDef(towerName)
    if not def then
        return 0
    end
    local base = parseCostValue(def.PlacePrice)
    local mult = 1
    if EnchantsModule and type(EnchantsModule.GetPlaceCostMulti) == "function" then
        local ok, m = pcall(EnchantsModule.GetPlaceCostMulti, LocalPlayer, towerName)
        if ok and type(m) == "number" then
            mult = m
        end
    end
    return math.floor(base * mult + 0.5)
end

local function getUpgradeCost(towerName, currentUpgradeAttr, towerModel)
    local def = getTowerDef(towerName)
    if not def or type(def.Upgrades) ~= "table" then
        return nil
    end
    local nextEntry = def.Upgrades[(tonumber(currentUpgradeAttr) or 0) + 2]
    if not nextEntry then
        return nil -- Already Max level
    end
    local base = parseCostValue(nextEntry.Price)
    local mult = 1
    if EnchantsModule and type(EnchantsModule.GetStatMulti) == "function" then
        local targetArg = towerModel or towerName
        local ok, m = pcall(EnchantsModule.GetStatMulti, LocalPlayer, targetArg, "Cost", "NOTID")
        if ok and type(m) == "number" then
            mult = m
        end
    end
    return math.floor(base * mult + 0.5)
end

local function getHotbarMap()
    local bySlot, byName = {}, {}
    local pg = LocalPlayer:FindFirstChildOfClass("PlayerGui")
    local placement = pg and pg:FindFirstChild("Placement")
    local hotbar = placement and placement:FindFirstChild("Hotbar")
    local main = hotbar and hotbar:FindFirstChild("Main")
    if not main then
        return bySlot, byName
    end
    for slotNum = 1, 6 do
        local frame = main:FindFirstChild(tostring(slotNum))
        local valObj = frame and frame:FindFirstChild("TowerName")
        if valObj and type(valObj.Value) == "string" and valObj.Value ~= "" then
            bySlot[slotNum] = valObj.Value
            if not byName[valObj.Value] then
                byName[valObj.Value] = slotNum
            end
        end
    end
    return bySlot, byName
end

local function resolveStepTowerName(step)
    local bySlot, byName = getHotbarMap()
    local mode = Config.UnitMatchMode
    local rawName = step.tower
    local slotNum = tonumber(step.slot)

    if mode == "Same Unit Name" then
        if rawName and byName[rawName] then
            return rawName
        end
        return nil
    elseif mode == "Hotbar Slot Only" then
        if slotNum and bySlot[slotNum] then
            return bySlot[slotNum]
        end
        return nil
    else
        -- Name -> Slot Fallback
        if rawName and byName[rawName] then
            return rawName
        elseif slotNum and bySlot[slotNum] then
            return bySlot[slotNum]
        end
        return nil
    end
end

local function getOwnedTowerCount(towerName)
    local folder = workspace:FindFirstChild("Towers")
    if not folder then
        return 0
    end
    local count = 0
    local uid = LocalPlayer.UserId
    for _, child in ipairs(folder:GetChildren()) do
        if child.Name == towerName and child:GetAttribute("Owner") == uid then
            count = count + 1
        end
    end
    return count
end

local function getMaxPlacementsForTower(towerName)
    local def = getTowerDef(towerName)
    local baseMax = def and tonumber(def.Max)
    if EnchantsModule and type(EnchantsModule.GetPlacementInfo) == "function" then
        local ok, cap = pcall(EnchantsModule.GetPlacementInfo, LocalPlayer, towerName, baseMax)
        if ok and type(cap) == "number" then
            return cap
        end
    end
    return baseMax or 999
end

local function parseHoldWavesSet()
    local set = {}
    for token in string.gmatch(Config.HoldWavesText or "", "%d+") do
        local num = tonumber(token)
        if num then
            set[num] = true
        end
    end
    return set
end

-- Forward UI refresh callbacks
local uiRefreshStatus = function() end
local uiRefreshSteps = function() end
local uiRefreshLogs = function() end
local uiRefreshMacroList = function() end

local function addLog(msg)
    local line = string.format("[%s] %s", os.date("%H:%M:%S"), tostring(msg))
    table.insert(Hub.Logs, line)
    while #Hub.Logs > 120 do
        table.remove(Hub.Logs, 1)
    end
    uiRefreshLogs()
end

local function copyTextToClipboard(text)
    local fn = setclipboard or toclipboard or (Clipboard and Clipboard.set)
    if type(fn) == "function" then
        local ok = pcall(fn, text)
        return ok
    end
    return false
end

-- Deterministic Placement Solver (NO JIGGLE, TowerArea + Footprint overlap check)
local SPIRAL_RADII = { 1.5, 3.0, 4.5, 6.2, 8.2, 10.5, 13.2, 16.5, 20.5 }

local function buildPlacementExcludeList(mapFolder)
    table.clear(excludeTemp)
    local char = LocalPlayer.Character
    if char then
        table.insert(excludeTemp, char)
    end
    for _, folderName in ipairs({ "Enemies", "Towers", "TowerHelpers", "Summoner", "Visuals" }) do
        local inst = workspace:FindFirstChild(folderName)
        if inst then
            table.insert(excludeTemp, inst)
        end
    end
    if mapFolder then
        local sp = mapFolder:FindFirstChild("Spawn")
        if sp then
            table.insert(excludeTemp, sp)
        end
    end
    placementRayParams.FilterDescendantsInstances = excludeTemp
end

local function getTowerTemplateAndMetrics(towerName)
    local towersStorage = ReplicatedStorage:FindFirstChild("Towers")
    local template = nil
    if towersStorage then
        local ignoreFolder = towersStorage:FindFirstChild("Ignore")
        template = (ignoreFolder and ignoreFolder:FindFirstChild(towerName)) or towersStorage:FindFirstChild(towerName)
    end
    local def = getTowerDef(towerName)
    local yOffset = (tonumber(def and def.Offset) or 0)
    if template and template:IsA("Model") then
        local _, bbox = template:GetBoundingBox()
        yOffset = bbox.Y * 0.5 + yOffset
    else
        yOffset = 2 + yOffset
    end

    local footOffset = Vector3.zero
    local footRadius = tonumber(def and def.HitboxRadius) or 1.5
    if MiscModule and type(MiscModule.GetFootprint) == "function" then
        local realModel = towersStorage and towersStorage:FindFirstChild(towerName) or template
        if realModel then
            local okF, off, rad = pcall(MiscModule.GetFootprint, realModel, def)
            if okF and typeof(off) == "Vector3" and type(rad) == "number" then
                footOffset = off
                footRadius = rad
            end
        end
    end

    return yOffset, footOffset, footRadius
end

local function populateOccupiedCache()
    table.clear(occupiedTemp)
    local folder = workspace:FindFirstChild("Towers")
    if not folder then
        return
    end
    for _, child in ipairs(folder:GetChildren()) do
        local fc = child:GetAttribute("FootCenter")
        if typeof(fc) ~= "Vector3" then
            if child:IsA("Model") then
                fc = (child.PrimaryPart and child.PrimaryPart.Position) or child:GetPivot().Position
            elseif child:IsA("BasePart") then
                fc = child.Position
            end
        end
        if typeof(fc) == "Vector3" then
            local rad = tonumber(child:GetAttribute("HitboxRadius")) or 1.5
            table.insert(occupiedTemp, {
                x = fc.X,
                z = fc.Z,
                r = rad,
            })
        end
    end
end

local function tryPlacementCandidate(cx, cy, cz, rotRad, yOffset, footOffset, footRadius)
    -- Prefer a tight ray right above recorded Y first so roofs/awnings do not intercept
    local hit = workspace:Raycast(Vector3.new(cx, cy + 3.0, cz), Vector3.new(0, -12, 0), placementRayParams)
    if not hit or not hit.Instance then
        hit = workspace:Raycast(Vector3.new(cx, cy + 30, cz), Vector3.new(0, -75, 0), placementRayParams)
    end
    if not hit or not hit.Instance then
        return nil
    end
    local parent = hit.Instance.Parent
    if not parent or parent.Name ~= "TowerArea" then
        return nil
    end

    local pivotCF = CFrame.new(hit.Position.X, hit.Position.Y + yOffset, hit.Position.Z) * CFrame.Angles(0, rotRad, 0)
    local footWorld = (pivotCF * CFrame.new(footOffset)).Position
    local fx, fz = footWorld.X, footWorld.Z

    for _, occ in ipairs(occupiedTemp) do
        local dx = fx - occ.x
        local dz = fz - occ.z
        local minDist = footRadius + occ.r
        if (dx * dx + dz * dz) < (minDist * minDist) then
            return nil
        end
    end

    return pivotCF
end

local function findValidPlacementCFrame(towerName, desiredPos, rotDeg)
    local mapFolder = workspace:FindFirstChild("Map")
    if not mapFolder then
        return nil, "workspace.Map not found"
    end

    buildPlacementExcludeList(mapFolder)
    populateOccupiedCache()

    local yOffset, footOffset, footRadius = getTowerTemplateAndMetrics(towerName)
    local rotRad = math.rad(tonumber(rotDeg) or 0)

    -- Pass 1: Exact recorded position
    local exactCF = tryPlacementCandidate(desiredPos.X, desiredPos.Y, desiredPos.Z, rotRad, yOffset, footOffset, footRadius)
    if exactCF then
        return exactCF, "Exact"
    end

    -- Pass 2: Deterministic concentric rings around desired spot (no random jiggle)
    for _, radius in ipairs(SPIRAL_RADII) do
        local steps = math.clamp(math.floor(radius * 3), 8, 24)
        for i = 0, steps - 1 do
            local ang = (i / steps) * math.pi * 2
            local cx = desiredPos.X + math.cos(ang) * radius
            local cz = desiredPos.Z + math.sin(ang) * radius
            local ringCF = tryPlacementCandidate(cx, desiredPos.Y, cz, rotRad, yOffset, footOffset, footRadius)
            if ringCF then
                return ringCF, string.format("Nearby (+%.1fs)", radius)
            end
        end
    end

    -- Pass 3: Fallback scan across closest TowerArea parts (clamped closest interior point first)
    table.clear(areaPartsTemp)
    for _, desc in ipairs(mapFolder:GetDescendants()) do
        if desc:IsA("BasePart") and desc.Parent and desc.Parent.Name == "TowerArea" then
            local hx = math.max(0, desc.Size.X * 0.5 - footRadius)
            local hz = math.max(0, desc.Size.Z * 0.5 - footRadius)
            local lp = desc.CFrame:PointToObjectSpace(desiredPos)
            local cx = math.clamp(lp.X, -hx, hx)
            local cz = math.clamp(lp.Z, -hz, hz)
            local closestW = (desc.CFrame * CFrame.new(cx, 0, cz)).Position
            local distSq = (closestW.X - desiredPos.X) ^ 2 + (closestW.Z - desiredPos.Z) ^ 2
            table.insert(areaPartsTemp, { part = desc, distSq = distSq, cx = cx, cz = cz, hx = hx, hz = hz })
        end
    end
    table.sort(areaPartsTemp, function(a, b)
        return a.distSq < b.distSq
    end)

    local spacing = math.max(2.2, footRadius * 2 + 0.1)
    for _, item in ipairs(areaPartsTemp) do
        local part = item.part
        local topY = part.Position.Y + part.Size.Y * 0.5
        local nearW = (part.CFrame * CFrame.new(item.cx, 0, item.cz)).Position
        local nearCF = tryPlacementCandidate(nearW.X, topY, nearW.Z, rotRad, yOffset, footOffset, footRadius)
        if nearCF then
            return nearCF, "Fallback TowerArea"
        end

        local xSteps = math.min(12, math.max(0, math.floor((item.hx * 2) / spacing)))
        local zSteps = math.min(12, math.max(0, math.floor((item.hz * 2) / spacing)))
        for ix = 0, xSteps do
            local localX = (xSteps == 0) and 0 or (-item.hx + (ix / xSteps) * (item.hx * 2))
            for iz = 0, zSteps do
                local localZ = (zSteps == 0) and 0 or (-item.hz + (iz / zSteps) * (item.hz * 2))
                local worldPos = (part.CFrame * CFrame.new(localX, 0, localZ)).Position
                local areaCF = tryPlacementCandidate(worldPos.X, topY, worldPos.Z, rotRad, yOffset, footOffset, footRadius)
                if areaCF then
                    return areaCF, "Fallback TowerArea"
                end
            end
        end
    end

    return nil, "No unobstructed TowerArea found"
end

-- Extract clean yaw angle from CFrame
local function getYawDegrees(cf)
    local _, ry, _ = cf:ToEulerAnglesYXZ()
    return math.floor(math.deg(ry) * 10 + 0.5) / 10
end

local function toFlatYawCF(rawCF)
    local _, ry, _ = rawCF:ToEulerAnglesYXZ()
    return CFrame.new(rawCF.Position) * CFrame.Angles(0, ry, 0)
end

-- Deterministic Map Anchor (handles random world-space arena X/Z offsets across OFNTD matches)
local function getMapAnchorCFrame(preferredKind)
    local map = workspace:FindFirstChild("Map")
    if not map then
        return nil, nil
    end

    local function byKind(kind)
        if kind == "SpawnPart" then
            local sp = map:FindFirstChild("Spawn")
            if sp then
                if sp:IsA("BasePart") then
                    return toFlatYawCF(sp.CFrame), "SpawnPart"
                end
                local parts = {}
                for _, d in ipairs(sp:GetDescendants()) do
                    if d:IsA("BasePart") then
                        table.insert(parts, d)
                    end
                end
                if #parts > 0 then
                    table.sort(parts, function(a, b)
                        return a:GetFullName() < b:GetFullName()
                    end)
                    return toFlatYawCF(parts[1].CFrame), "SpawnPart"
                end
            end
        elseif kind == "PrimaryPart" then
            if map:IsA("Model") and map.PrimaryPart then
                return toFlatYawCF(map.PrimaryPart.CFrame), "PrimaryPart"
            end
        elseif kind == "TowerAreaBounds" then
            local minX, minY, minZ = math.huge, math.huge, math.huge
            local maxX, maxY, maxZ = -math.huge, -math.huge, -math.huge
            local found = false
            for _, d in ipairs(map:GetDescendants()) do
                if d:IsA("BasePart") and d.Parent and d.Parent.Name == "TowerArea" then
                    found = true
                    local p = d.Position
                    if p.X < minX then minX = p.X end
                    if p.Y < minY then minY = p.Y end
                    if p.Z < minZ then minZ = p.Z end
                    if p.X > maxX then maxX = p.X end
                    if p.Y > maxY then maxY = p.Y end
                    if p.Z > maxZ then maxZ = p.Z end
                end
            end
            if found then
                return CFrame.new((minX + maxX) * 0.5, (minY + maxY) * 0.5, (minZ + maxZ) * 0.5), "TowerAreaBounds"
            end
        end
        return nil, nil
    end

    if type(preferredKind) == "string" and preferredKind ~= "" then
        local cf, k = byKind(preferredKind)
        if cf then
            return cf, k
        end
    end

    for _, k in ipairs({ "SpawnPart", "PrimaryPart", "TowerAreaBounds" }) do
        local cf, outKind = byKind(k)
        if cf then
            return cf, outKind
        end
    end
    return nil, nil
end

local function encodeStepPlacement(cf)
    local out = {
        pos = {
            x = math.floor(cf.Position.X * 1000 + 0.5) / 1000,
            y = math.floor(cf.Position.Y * 1000 + 0.5) / 1000,
            z = math.floor(cf.Position.Z * 1000 + 0.5) / 1000,
        },
        rotY = getYawDegrees(cf),
    }
    local anchorCF, anchorKind = getMapAnchorCFrame(nil)
    if anchorCF then
        local relCF = anchorCF:ToObjectSpace(cf)
        out.anchorKind = anchorKind
        out.relPos = {
            x = math.floor(relCF.Position.X * 1000 + 0.5) / 1000,
            y = math.floor(relCF.Position.Y * 1000 + 0.5) / 1000,
            z = math.floor(relCF.Position.Z * 1000 + 0.5) / 1000,
        }
        out.relRotY = getYawDegrees(relCF)
    end
    return out
end

local function resolveStepTargetCFrame(step)
    if type(step.relPos) == "table" then
        local anchorCF = getMapAnchorCFrame(step.anchorKind)
        if anchorCF then
            local relVec = Vector3.new(tonumber(step.relPos.x) or 0, tonumber(step.relPos.y) or 0, tonumber(step.relPos.z) or 0)
            local relYaw = math.rad(tonumber(step.relRotY) or 0)
            local worldCF = anchorCF * CFrame.new(relVec) * CFrame.Angles(0, relYaw, 0)
            return worldCF.Position, getYawDegrees(worldCF), worldCF, true
        end
    end
    local p = step.pos
    if type(p) ~= "table" then
        return nil, nil, nil, false
    end
    local wPos = Vector3.new(tonumber(p.x) or 0, tonumber(p.y) or 0, tonumber(p.z) or 0)
    local rotDeg = tonumber(step.rotY) or 0
    local wCF = CFrame.new(wPos) * CFrame.Angles(0, math.rad(rotDeg), 0)
    return wPos, rotDeg, wCF, false
end

-- Official Placement Client Handshake (from Placement.lcl)
local function sendStopSettingsHandshake()
    if not StopSettingsRemote then
        return
    end
    pcall(StopSettingsRemote.FireServer, StopSettingsRemote, "Reset")
    for _ = 1, 68 do
        pcall(StopSettingsRemote.FireServer, StopSettingsRemote)
    end
end

-- Macro Persistence
local function sanitizeMacroName(name)
    local clean = tostring(name or "default"):gsub("[^%w%-%_]", "_"):gsub("^_+", ""):gsub("_+$", "")
    if clean == "" then
        clean = "default"
    end
    return clean
end

local function macroPath(name)
    return MACRO_DIR .. "/" .. sanitizeMacroName(name) .. ".json"
end

local function getAutoMacroName()
    local mapPart = tostring(Config.MapKey or "1")
    return string.format("map_%s_n%d_d%d", mapPart, Config.NightNum, Config.DiffIdx)
end

local function listMacroFiles()
    ensureDir(MACRO_DIR)
    local names = {}
    if type(listfiles) ~= "function" then
        return names
    end
    local ok, files = pcall(listfiles, MACRO_DIR)
    if not ok or type(files) ~= "table" then
        return names
    end
    for _, fullPath in ipairs(files) do
        local base = tostring(fullPath):match("([^/\\]+)%.json$")
        if base then
            table.insert(names, base)
        end
    end
    table.sort(names)
    return names
end

local function saveMacroToDisk(name)
    local cleanName = sanitizeMacroName(name)
    Hub.LoadedMacroName = cleanName
    Config.LastMacroName = cleanName
    saveInGameConfig()

    local payload = {
        version = 1,
        mapKey = Config.MapKey,
        night = Config.NightNum,
        difficulty = Config.DiffIdx,
        steps = Hub.MacroSteps,
    }
    local ok, encoded = pcall(HttpService.JSONEncode, HttpService, payload)
    if not ok then
        addLog("Failed to encode macro JSON.")
        return false
    end
    local wrote = atomicWriteFile(macroPath(cleanName), encoded)
    if wrote then
        addLog(string.format("Saved macro '%s' (%d steps).", cleanName, #Hub.MacroSteps))
        uiRefreshMacroList()
        uiRefreshStatus()
    end
    return wrote
end

local function loadMacroFromDisk(name, silentIfMissing)
    local cleanName = sanitizeMacroName(name)
    local raw = safeReadFile(macroPath(cleanName))
    if not raw then
        if not silentIfMissing then
            addLog("Macro file not found: " .. cleanName)
        end
        return false
    end
    local ok, decoded = pcall(HttpService.JSONDecode, HttpService, raw)
    if not ok or type(decoded) ~= "table" or type(decoded.steps) ~= "table" then
        addLog("Corrupt macro JSON: " .. cleanName)
        return false
    end
    Hub.LoadedMacroName = cleanName
    Config.LastMacroName = cleanName
    Hub.MacroSteps = decoded.steps
    local maxUid = 0
    for _, st in ipairs(Hub.MacroSteps) do
        local u = tonumber(st.unit) or 0
        if u > maxUid then
            maxUid = u
        end
    end
    Hub.NextUnitId = maxUid + 1
    if not Hub.Playing and not Hub.Recording then
        Hub.AutoPlayAttemptedRound = false
    end
    saveInGameConfig()
    addLog(string.format("Loaded macro '%s' (%d steps).", cleanName, #Hub.MacroSteps))
    uiRefreshSteps()
    uiRefreshStatus()
    return true
end

local function deleteMacroFromDisk(name)
    local cleanName = sanitizeMacroName(name)
    if type(delfile) ~= "function" then
        return false
    end
    local p = macroPath(cleanName)
    if isfile then
        local okE, ex = pcall(isfile, p)
        if okE and ex then
            pcall(delfile, p)
            addLog("Deleted macro: " .. cleanName)
            uiRefreshMacroList()
            return true
        end
    end
    return false
end

-- Safe Single-Install __namecall Hook (tracks explicit Place/Sell calls cleanly)
local function handleNamecall(self, method, args)
    if not isAlive() or not Hub.Recording or Hub.Playing then
        return
    end
    if method ~= "FireServer" or typeof(self) ~= "Instance" then
        return
    end
    if self == SummonTowerRemote then
        local tName = args[1]
        local cf = args[2]
        if type(tName) == "string" and typeof(cf) == "CFrame" then
            Hub.PendingHookPlaces = Hub.PendingHookPlaces or {}
            table.insert(Hub.PendingHookPlaces, {
                tower = tName,
                cf = cf,
                expiresAt = os.clock() + 3.0,
            })
        end
    elseif self == SellRemote then
        local m = args[1]
        if typeof(m) == "Instance" then
            Hub.PendingHookSell[m] = os.clock() + 2.0
        end
    elseif self == UnitManagerRemote then
        local m, action = args[1], args[2]
        if typeof(m) == "Instance" and action == "Sell" then
            Hub.PendingHookSell[m] = os.clock() + 2.0
        end
    end
end

ENV.__FNTD_ACTIVE_NAMECALL_CB = handleNamecall

if not ENV.__FNTD_NAMECALL_HOOKED
    and type(hookmetamethod) == "function"
    and type(getnamecallmethod) == "function"
    and type(checkcaller) == "function"
then
    pcall(function()
        local oldNamecall
        oldNamecall = hookmetamethod(game, "__namecall", function(self, ...)
            if not checkcaller() then
                local cb = ENV.__FNTD_ACTIVE_NAMECALL_CB
                if cb then
                    local method = getnamecallmethod()
                    if method == "FireServer" then
                        pcall(cb, self, method, { ... })
                    end
                end
            end
            return oldNamecall(self, ...)
        end)
        ENV.__FNTD_NAMECALL_HOOKED = true
    end)
end

-- Live Tower Tracking (supports Recording Place / Upgrade / Target / Sell accurately)
local function bindTowerModel(towerModel)
    if not towerModel or not towerModel:IsA("Model") or Hub.ModelToUnitId[towerModel] ~= nil then
        return
    end

    -- Owner attribute may replicate slightly after ChildAdded
    local deadline = os.clock() + 1.5
    local owner = towerModel:GetAttribute("Owner")
    while owner == nil and os.clock() < deadline and isAlive() do
        task.wait(0.03)
        owner = towerModel:GetAttribute("Owner")
    end

    if not isAlive() or owner ~= LocalPlayer.UserId then
        return
    end

    -- Ignore towers spawned automatically by our own Playback engine
    if Hub.ExpectingSpawnName == towerModel.Name and (os.clock() - (Hub.ExpectingSpawnAt or 0)) < 1.8 then
        Hub.LastSpawnedModel = towerModel
        return
    end

    local uid = Hub.NextUnitId
    Hub.NextUnitId = uid + 1
    Hub.ModelToUnitId[towerModel] = uid
    Hub.UnitIdToModel[uid] = towerModel

    if Hub.Recording and not Hub.Playing then
        local cf = towerModel:GetPivot()
        if Hub.PendingHookPlaces then
            local now = os.clock()
            for i = #Hub.PendingHookPlaces, 1, -1 do
                if Hub.PendingHookPlaces[i].expiresAt < now then
                    table.remove(Hub.PendingHookPlaces, i)
                end
            end
            for i = 1, #Hub.PendingHookPlaces do
                local item = Hub.PendingHookPlaces[i]
                if item.tower == towerModel.Name then
                    cf = item.cf
                    table.remove(Hub.PendingHookPlaces, i)
                    break
                end
            end
        end
        local _, byName = getHotbarMap()
        local coords = encodeStepPlacement(cf)
        table.insert(Hub.MacroSteps, {
            action = "Place",
            unit = uid,
            tower = towerModel.Name,
            slot = byName[towerModel.Name],
            pos = coords.pos,
            rotY = coords.rotY,
            anchorKind = coords.anchorKind,
            relPos = coords.relPos,
            relRotY = coords.relRotY,
            wave = math.max(1, getCurrentWave()),
            time = math.floor(getMatchElapsed() * 100 + 0.5) / 100,
            cost = getPlaceCost(towerModel.Name),
        })
        addLog(string.format("Rec: Place #%d %s (W%d)", uid, towerModel.Name, getCurrentWave()))
        uiRefreshSteps()
        uiRefreshStatus()
    end

    local lastRecordedUpgrade = tonumber(towerModel:GetAttribute("Upgrade")) or 0
    trackTowerConn(towerModel:GetAttributeChangedSignal("Upgrade"):Connect(function()
        if not isAlive() or not Hub.Recording or Hub.Playing then
            return
        end
        local newLevel = tonumber(towerModel:GetAttribute("Upgrade")) or 0
        if newLevel > lastRecordedUpgrade then
            local prevLevel = lastRecordedUpgrade
            lastRecordedUpgrade = newLevel
            local estCost = getUpgradeCost(towerModel.Name, prevLevel, towerModel) or 0
            table.insert(Hub.MacroSteps, {
                action = "Upgrade",
                unit = uid,
                tower = towerModel.Name,
                level = newLevel,
                wave = math.max(1, getCurrentWave()),
                time = math.floor(getMatchElapsed() * 100 + 0.5) / 100,
                cost = estCost,
            })
            addLog(string.format("Rec: Upgrade #%d -> Lv%d (W%d)", uid, newLevel, getCurrentWave()))
            uiRefreshSteps()
            uiRefreshStatus()
        end
    end))

    local lastPrio = tostring(towerModel:GetAttribute("Priority") or "First")
    trackTowerConn(towerModel:GetAttributeChangedSignal("Priority"):Connect(function()
        if not isAlive() or not Hub.Recording or Hub.Playing then
            return
        end
        local newPrio = tostring(towerModel:GetAttribute("Priority") or "")
        if newPrio ~= "" and newPrio ~= lastPrio then
            lastPrio = newPrio
            table.insert(Hub.MacroSteps, {
                action = "Target",
                unit = uid,
                tower = towerModel.Name,
                priority = newPrio,
                wave = math.max(1, getCurrentWave()),
                time = math.floor(getMatchElapsed() * 100 + 0.5) / 100,
            })
            addLog(string.format("Rec: Target #%d -> %s (W%d)", uid, newPrio, getCurrentWave()))
            uiRefreshSteps()
            uiRefreshStatus()
        end
    end))
end

local function connectWorkspaceTowers()
    local towersFolder = workspace:FindFirstChild("Towers")
    if not towersFolder or Hub.BoundTowersFolder == towersFolder then
        return
    end
    Hub.BoundTowersFolder = towersFolder
    trackConn(towersFolder.ChildAdded:Connect(function(child)
        spawnTracked(function()
            bindTowerModel(child)
        end)
    end))
    trackConn(towersFolder.ChildRemoved:Connect(function(child)
        local uid = Hub.ModelToUnitId[child]
        if not uid then
            return
        end
        Hub.ModelToUnitId[child] = nil
        if Hub.UnitIdToModel[uid] == child then
            Hub.UnitIdToModel[uid] = nil
        end

        if Hub.Recording and not Hub.Playing then
            local explicitHookSell = Hub.PendingHookSell[child] and os.clock() <= Hub.PendingHookSell[child]
            Hub.PendingHookSell[child] = nil
            task.wait(0.05)
            local stillInMatch = (not Hub.MatchEnded) and isModeLoaded() and getCurrentWave() >= 1
            if isAlive() and (explicitHookSell or stillInMatch) then
                table.insert(Hub.MacroSteps, {
                    action = "Sell",
                    unit = uid,
                    tower = child.Name,
                    wave = math.max(1, getCurrentWave()),
                    time = math.floor(getMatchElapsed() * 100 + 0.5) / 100,
                })
                addLog(string.format("Rec: Sell #%d %s (W%d @ %.1fs)", uid, child.Name, getCurrentWave(), getMatchElapsed()))
                uiRefreshSteps()
                uiRefreshStatus()
            end
        end
    end))
end

local function snapshotExistingTowersForRecording()
    local towersFolder = workspace:FindFirstChild("Towers")
    if not towersFolder then
        return
    end
    local uidOwner = LocalPlayer.UserId
    local _, byName = getHotbarMap()
    for _, child in ipairs(towersFolder:GetChildren()) do
        if child:IsA("Model") and child:GetAttribute("Owner") == uidOwner and Hub.ModelToUnitId[child] == nil then
            local uid = Hub.NextUnitId
            Hub.NextUnitId = uid + 1
            Hub.ModelToUnitId[child] = uid
            Hub.UnitIdToModel[uid] = child

            local cf = child:GetPivot()
            local coords = encodeStepPlacement(cf)
            table.insert(Hub.MacroSteps, {
                action = "Place",
                unit = uid,
                tower = child.Name,
                slot = byName[child.Name],
                pos = coords.pos,
                rotY = coords.rotY,
                anchorKind = coords.anchorKind,
                relPos = coords.relPos,
                relRotY = coords.relRotY,
                wave = math.max(1, getCurrentWave()),
                time = 0,
                cost = getPlaceCost(child.Name),
            })

            local curUpg = tonumber(child:GetAttribute("Upgrade")) or 0
            for lvl = 1, curUpg do
                table.insert(Hub.MacroSteps, {
                    action = "Upgrade",
                    unit = uid,
                    tower = child.Name,
                    level = lvl,
                    wave = math.max(1, getCurrentWave()),
                    time = 0,
                    cost = getUpgradeCost(child.Name, lvl - 1, child) or 0,
                })
            end
            bindTowerModel(child)
        end
    end
end

-- Macro Playback Engine (NO jitter/jiggle)
local function stopPlayback(reason)
    if not Hub.Playing and Hub.CurrentStepIndex == 0 then
        return
    end
    Hub.Playing = false
    Hub.PlayToken = Hub.PlayToken + 1
    Hub.CurrentStepIndex = 0
    Hub.ExpectingSpawnName = nil
    if reason then
        addLog("Playback stopped: " .. tostring(reason))
    end
    uiRefreshStatus()
    uiRefreshSteps()
end

local function waitForStepTimingAndCost(step, token, requiredCash)
    local mode = Config.TimingMode
    local stepWave = tonumber(step.wave) or 1
    local stepTime = tonumber(step.time) or 0

    while isAlive() and Hub.Playing and Hub.PlayToken == token and not Hub.MatchEnded do
        local curWave = getCurrentWave()
        local curElapsed = getMatchElapsed()
        local curMoney = getPlayerMoney()

        local waveOk = true
        local timeOk = true
        local cashOk = (curMoney >= (requiredCash or 0))

        if mode == "Wave + Cash (Fast)" then
            waveOk = (curWave >= stepWave)
        elseif mode == "Wave + Cash (Sell Timed)" then
            waveOk = (curWave >= stepWave)
            if step.action == "Sell" then
                timeOk = (curElapsed >= stepTime)
            end
        elseif mode == "Exact (Wave + Time)" then
            waveOk = (curWave >= stepWave)
            timeOk = (curElapsed >= stepTime)
        elseif mode == "Cash Only (Fast)" then
            if step.action == "Sell" then
                waveOk = (curWave >= stepWave)
            end
        end

        if waveOk and timeOk and cashOk then
            return true
        end

        task.wait(0.1)
    end

    return false
end

local function executePlaceStep(step, token)
    -- Wait briefly for SummonTowerRemote and Hotbar if match just started
    local depDeadline = os.clock() + 6.0
    while isAlive() and Hub.Playing and Hub.PlayToken == token and not Hub.MatchEnded do
        resolveGameDeps(0)
        local bySlot = getHotbarMap()
        if SummonTowerRemote and next(bySlot) ~= nil then
            break
        end
        if os.clock() >= depDeadline then
            break
        end
        task.wait(0.08)
    end

    if not SummonTowerRemote then
        return false, "SummonTower remote missing"
    end

    local resolvedTower = resolveStepTowerName(step)
    if not resolvedTower then
        local msg = "Unit not in Hotbar: " .. tostring(step.tower)
        if Config.SkipMissingUnits then
            Hub.SkippedUnits[step.unit] = true
            addLog("Skipped Place #" .. tostring(step.unit) .. " (" .. msg .. ")")
            return true
        end
        return false, msg
    end

    local maxAllowed = getMaxPlacementsForTower(resolvedTower)
    if getOwnedTowerCount(resolvedTower) >= maxAllowed then
        Hub.SkippedUnits[step.unit] = true
        addLog(string.format("Max cap (%d) reached for %s; skipped #%d.", maxAllowed, resolvedTower, tonumber(step.unit) or 0))
        return true
    end

    local cost = getPlaceCost(resolvedTower)
    if not waitForStepTimingAndCost(step, token, cost) then
        return false, "Cancelled"
    end

    -- Ensure workspace.Map has replicated before computing exact/map-relative coordinates
    local mapDeadline = os.clock() + 5.0
    while isAlive() and Hub.Playing and Hub.PlayToken == token and not Hub.MatchEnded and os.clock() < mapDeadline do
        if getMapAnchorCFrame(step.anchorKind) ~= nil then
            break
        end
        task.wait(0.08)
    end

    local desiredVec, desiredRotDeg, exactCF, usedMapAnchor = resolveStepTargetCFrame(step)
    if not desiredVec or not exactCF then
        return false, "Invalid step coordinates"
    end

    local preExisting = {}
    local curTowers = workspace:FindFirstChild("Towers")
    if curTowers then
        for _, ch in ipairs(curTowers:GetChildren()) do
            preExisting[ch] = true
        end
    end

    local function findNewlySpawnedTower()
        if Hub.LastSpawnedModel and Hub.LastSpawnedModel.Parent and not preExisting[Hub.LastSpawnedModel] then
            return Hub.LastSpawnedModel
        end
        local tFolder = workspace:FindFirstChild("Towers")
        if tFolder then
            for _, ch in ipairs(tFolder:GetChildren()) do
                if not preExisting[ch]
                    and ch.Name == resolvedTower
                    and ch:GetAttribute("Owner") == LocalPlayer.UserId
                    and Hub.ModelToUnitId[ch] == nil
                then
                    return ch
                end
            end
        end
        return nil
    end

    local attempts = 0
    local loggedWait = false
    while isAlive() and Hub.Playing and Hub.PlayToken == token and not Hub.MatchEnded do
        -- Re-resolve target CFrame if map anchor was not yet available on initial check
        if not usedMapAnchor and type(step.relPos) == "table" then
            local dv, dr, ecf, uMap = resolveStepTargetCFrame(step)
            if dv and ecf then
                desiredVec, desiredRotDeg, exactCF, usedMapAnchor = dv, dr, ecf, uMap
            end
        end

        -- Check if previous attempt spawned slightly late before firing again
        local lateSpawn = findNewlySpawnedTower()
        if lateSpawn then
            Hub.ExpectingSpawnName = nil
            Hub.ModelToUnitId[lateSpawn] = step.unit
            Hub.UnitIdToModel[step.unit] = lateSpawn
            addLog(string.format("Placed #%d %s (%s)", tonumber(step.unit) or 0, resolvedTower, usedMapAnchor and "Exact Map-Rel" or "Exact"))
            return true
        end
        if getOwnedTowerCount(resolvedTower) >= maxAllowed then
            Hub.SkippedUnits[step.unit] = true
            addLog(string.format("Max cap (%d) reached for %s; skipped #%d.", maxAllowed, resolvedTower, tonumber(step.unit) or 0))
            return true
        end

        attempts = attempts + 1
        local cf, areaTag
        if attempts <= 2 or not Config.AllowPlacementFallbacks then
            -- Place strictly at recorded (map-relative) spot unless user enabled Fallbacks
            cf = exactCF
            areaTag = usedMapAnchor and "Exact Map-Rel" or "Exact"
        else
            cf, areaTag = findValidPlacementCFrame(resolvedTower, desiredVec, desiredRotDeg)
        end

        if not cf then
            if not loggedWait then
                loggedWait = true
                addLog(string.format("Waiting for valid placement spot (#%d %s): %s", tonumber(step.unit) or 0, resolvedTower, tostring(areaTag)))
            end
            task.wait(0.35)
        else
            Hub.LastSpawnedModel = nil
            Hub.ExpectingSpawnName = resolvedTower
            Hub.ExpectingSpawnAt = os.clock()

            if not Hub.TookStepRound or Hub.NeedStepRetry then
                if Config.AutoWalkOnStart and type(Hub.EnsureTookStepFn) == "function" then
                    Hub.EnsureTookStepFn(Hub.NeedStepRetry == true)
                end
            end

            sendStopSettingsHandshake()
            if findNewlySpawnedTower() then
                -- Spawned during handshake
                local earlySpawn = findNewlySpawnedTower()
                Hub.ExpectingSpawnName = nil
                Hub.ModelToUnitId[earlySpawn] = step.unit
                Hub.UnitIdToModel[step.unit] = earlySpawn
                addLog(string.format("Placed #%d %s (%s)", tonumber(step.unit) or 0, resolvedTower, tostring(areaTag)))
                return true
            end
            pcall(SummonTowerRemote.FireServer, SummonTowerRemote, resolvedTower, cf)

            local waitEnd = os.clock() + 0.65
            local placedModel = nil
            while os.clock() < waitEnd and isAlive() and Hub.Playing and Hub.PlayToken == token and not Hub.MatchEnded do
                placedModel = findNewlySpawnedTower()
                if placedModel then
                    break
                end
                task.wait(0.05)
            end

            Hub.ExpectingSpawnName = nil
            if placedModel then
                Hub.ModelToUnitId[placedModel] = step.unit
                Hub.UnitIdToModel[step.unit] = placedModel
                addLog(string.format("Placed #%d %s (%s)", tonumber(step.unit) or 0, resolvedTower, tostring(areaTag)))
                return true
            end

            if attempts == 4 and not loggedWait then
                loggedWait = true
                addLog(string.format("Waiting to place #%d %s (%s)...", tonumber(step.unit) or 0, resolvedTower, tostring(areaTag)))
            end
            task.wait(0.25)
        end
    end

    return false, "Cancelled"
end

local function executeUpgradeStep(step, token)
    if Hub.SkippedUnits[step.unit] then
        return true
    end
    local model = Hub.UnitIdToModel[step.unit]
    if not model or not model.Parent then
        addLog("Upgrade skipped (unit #" .. tostring(step.unit) .. " missing)")
        return true
    end
    if not UpgradeRemote then
        return false, "Upgrade remote missing"
    end

    local targetLv = tonumber(step.level) or ((tonumber(model:GetAttribute("Upgrade")) or 0) + 1)
    while isAlive() and Hub.Playing and Hub.PlayToken == token and not Hub.MatchEnded and model.Parent do
        local curLv = tonumber(model:GetAttribute("Upgrade")) or 0
        if curLv >= targetLv then
            return true
        end

        local cost = getUpgradeCost(model.Name, curLv, model)
        if not cost then
            addLog("Unit #" .. tostring(step.unit) .. " already at max upgrade.")
            return true
        end

        if not waitForStepTimingAndCost(step, token, cost) then
            return false, "Cancelled"
        end
        if not model.Parent then
            return true
        end

        local before = tonumber(model:GetAttribute("Upgrade")) or 0
        pcall(UpgradeRemote.FireServer, UpgradeRemote, model)

        local waitEnd = os.clock() + 0.7
        while os.clock() < waitEnd and isAlive() and Hub.Playing and Hub.PlayToken == token do
            if (tonumber(model:GetAttribute("Upgrade")) or 0) > before then
                break
            end
            task.wait(0.05)
        end
    end

    return true
end

local function executeTargetStep(step, token)
    if Hub.SkippedUnits[step.unit] then
        return true
    end
    local model = Hub.UnitIdToModel[step.unit]
    if not model or not model.Parent or not TargetRemote then
        return true
    end

    if not waitForStepTimingAndCost(step, token, 0) then
        return false, "Cancelled"
    end

    local wanted = tostring(step.priority or "")
    if wanted == "" then
        pcall(TargetRemote.FireServer, TargetRemote, model)
        return true
    end

    for _ = 1, 6 do
        if not isAlive() or not Hub.Playing or Hub.PlayToken ~= token or not model.Parent then
            break
        end
        if tostring(model:GetAttribute("Priority") or "") == wanted then
            return true
        end
        pcall(TargetRemote.FireServer, TargetRemote, model)
        task.wait(0.25)
    end
    return true
end

local function executeSellStep(step, token)
    if Hub.SkippedUnits[step.unit] then
        return true
    end
    local model = Hub.UnitIdToModel[step.unit]
    if not model or not model.Parent then
        return true
    end
    local remote = SellRemote or UnitManagerRemote
    if not remote then
        return false, "Sell remote missing"
    end

    if not waitForStepTimingAndCost(step, token, 0) then
        return false, "Cancelled"
    end
    if not model.Parent then
        return true
    end

    if SellRemote then
        pcall(SellRemote.FireServer, SellRemote, model)
    elseif UnitManagerRemote then
        pcall(UnitManagerRemote.FireServer, UnitManagerRemote, model, "Sell")
    end

    local waitEnd = os.clock() + 0.9
    while os.clock() < waitEnd and model.Parent and isAlive() do
        task.wait(0.05)
    end
    Hub.ModelToUnitId[model] = nil
    Hub.UnitIdToModel[step.unit] = nil
    addLog("Sold #" .. tostring(step.unit))
    return true
end

local function startAutoWalkLoop()
    if not Config.AutoWalkOnStart or Hub.AutoWalkRunning or Hub.Recording then
        return
    end
    if not isMatchActive() or Hub.MatchEnded then
        return
    end
    Hub.AutoWalkRunning = true
    Hub.AutoWalkLoggedRound = nil

    spawnTracked(function()
        pcall(function()
            local charWait = os.clock() + 3.0
            local char = LocalPlayer.Character
            local hum = char and char:FindFirstChildOfClass("Humanoid")
            local hrp = char and char:FindFirstChild("HumanoidRootPart")
            while isAlive() and Config.AutoWalkOnStart and not Hub.MatchEnded and (not hum or not hrp) and os.clock() < charWait do
                task.wait(0.05)
                char = LocalPlayer.Character
                hum = char and char:FindFirstChildOfClass("Humanoid")
                hrp = char and char:FindFirstChild("HumanoidRootPart")
            end
            if not (isAlive() and Config.AutoWalkOnStart and char and hum and hrp and hum.Parent and hrp.Parent) then
                return
            end

            -- Wait out spawn / teleport freeze (WalkSpeed == 0)
            local freezeWait = os.clock() + 1.5
            while isAlive() and Config.AutoWalkOnStart and hum.Parent and hum.WalkSpeed <= 0.1 and os.clock() < freezeWait do
                task.wait(0.05)
            end
            if not (isAlive() and Config.AutoWalkOnStart and hrp.Parent and hum.Parent) then
                return
            end

            -- Wait briefly for workspace.Map ground geometry to exist
            local mapWait = os.clock() + 2.5
            while isAlive() and Config.AutoWalkOnStart and not workspace:FindFirstChild("Map") and os.clock() < mapWait do
                task.wait(0.05)
            end
            if not (isAlive() and Config.AutoWalkOnStart and hrp.Parent and hum.Parent) then
                return
            end

            local walkRayParams = RaycastParams.new()
            walkRayParams.FilterType = Enum.RaycastFilterType.Exclude
            walkRayParams.RespectCanCollide = true
            local exc = { char }
            for _, fName in ipairs({ "Enemies", "Towers", "TowerHelpers", "Summoner", "Visuals" }) do
                local f = workspace:FindFirstChild(fName)
                if f then
                    table.insert(exc, f)
                end
            end
            walkRayParams.FilterDescendantsInstances = exc

            local standOffset = hum.HipHeight + hrp.Size.Y * 0.5
            if not Hub.WalkOriginPos then
                Hub.WalkOriginPos = hrp.Position
            end
            local originPos = Hub.WalkOriginPos
            local originY = originPos.Y

            local function getSafeGroundY(px, refY, pz)
                local hit = workspace:Raycast(Vector3.new(px, refY + 8, pz), Vector3.new(0, -24, 0), walkRayParams)
                if not hit or not hit.Instance then
                    return nil
                end
                if math.abs(hit.Position.Y - refY) > 10 then
                    return nil
                end
                return hit.Position.Y
            end

            local function checkStepProgress()
                if hrp.Parent and (hrp.Position - originPos).Magnitude >= 4.0 then
                    Hub.TookStepRound = true
                    Hub.NeedStepRetry = false
                end
            end

            local function walkSegmentSafe(segTarget, targetXZ, stopRadSq, segRadSq, segDeadline)
                local lastPos = hrp.Position
                local lastProgress = os.clock()
                local nextMoveAt = 0
                local sidestepCount = 0

                while isAlive() and Config.AutoWalkOnStart and not Hub.Recording and isMatchActive() and not Hub.MatchEnded and hrp.Parent and hum.Parent do
                    local cur = hrp.Position
                    checkStepProgress()

                    if cur.Y < (originY - 12) then
                        pcall(hum.MoveTo, hum, originPos)
                        return "unsafe"
                    end

                    local dx = targetXZ.X - cur.X
                    local dz = targetXZ.Z - cur.Z
                    if (dx * dx + dz * dz) <= stopRadSq then
                        return "arrived"
                    end
                    local sdx = segTarget.X - cur.X
                    local sdz = segTarget.Z - cur.Z
                    if (sdx * sdx + sdz * sdz) <= segRadSq then
                        return "segment"
                    end

                    -- Look ahead 2.8 studs to ensure solid walkable ground (never walk off ledge/void)
                    local flat = Vector3.new(sdx, 0, sdz)
                    if flat.Magnitude > 0.5 then
                        local probe = cur + flat.Unit * 2.8
                        if not getSafeGroundY(probe.X, cur.Y, probe.Z) then
                            pcall(hum.MoveTo, hum, cur)
                            return "unsafe"
                        end
                    end

                    local now = os.clock()
                    if now >= segDeadline then
                        return "timeout"
                    end
                    if now >= nextMoveAt then
                        pcall(hum.MoveTo, hum, segTarget)
                        nextMoveAt = now + 0.85
                    end

                    if (cur - lastPos).Magnitude >= 0.45 then
                        lastPos = cur
                        lastProgress = now
                    elseif (now - lastProgress) >= 0.6 then
                        sidestepCount = sidestepCount + 1
                        lastProgress = now
                        if sidestepCount == 1 then
                            hum.Jump = true
                        elseif sidestepCount >= 2 then
                            if flat.Magnitude > 0.2 then
                                local dir = flat.Unit
                                local sideSign = (sidestepCount % 2 == 0) and 1 or -1
                                local sidePt = cur + Vector3.new(-dir.Z * sideSign, 0, dir.X * sideSign) * 4.0
                                if getSafeGroundY(sidePt.X, cur.Y, sidePt.Z) then
                                    pcall(hum.MoveTo, hum, sidePt)
                                    task.wait(0.25)
                                end
                            end
                            return "stuck"
                        end
                        pcall(hum.MoveTo, hum, segTarget)
                    end
                    task.wait(0.04)
                end
                if hrp.Parent and hum.Parent then
                    pcall(hum.MoveTo, hum, hrp.Position)
                end
                return "abort"
            end

            local function tryPathfindTo(destXZ)
                local gy = getSafeGroundY(destXZ.X, originY, destXZ.Z)
                if not gy then
                    return false
                end
                local destPos = Vector3.new(destXZ.X, gy + standOffset, destXZ.Z)
                local okPath, path = pcall(function()
                    local p = PathfindingService:CreatePath({
                        AgentRadius = 2.0,
                        AgentHeight = 5,
                        AgentCanJump = true,
                        WaypointSpacing = 6.0,
                    })
                    p:ComputeAsync(hrp.Position, destPos)
                    return p
                end)
                if not (okPath and path and path.Status == Enum.PathStatus.Success) then
                    return false
                end
                local wps = path:GetWaypoints()
                if #wps < 2 then
                    return false
                end

                for i = 2, #wps do
                    if not isAlive() or not Config.AutoWalkOnStart or Hub.Recording or not isMatchActive() or Hub.MatchEnded or not hrp.Parent or not hum.Parent then
                        return false
                    end
                    local wp = wps[i]
                    if not getSafeGroundY(wp.Position.X, wp.Position.Y, wp.Position.Z) then
                        return false
                    end
                    if wp.Action == Enum.PathWaypointAction.Jump then
                        hum.Jump = true
                    end
                    local wpReachSq = (i < #wps) and 12.0 or 8.0
                    local res = walkSegmentSafe(wp.Position, destXZ, 8.0, wpReachSq, os.clock() + 3.0)
                    if res == "arrived" then
                        return true
                    elseif res == "abort" or res == "unsafe" or res == "stuck" or res == "timeout" then
                        return false
                    end
                end
                return true
            end

            local function buildCandidates()
                local list = {}
                -- Primary safe circular patrol ring around spawn/center
                for _, rad in ipairs({ 14, 18, 10 }) do
                    for k = 0, 7 do
                        local ang = (k / 8) * math.pi * 2
                        local px = originPos.X + math.cos(ang) * rad
                        local pz = originPos.Z + math.sin(ang) * rad
                        local gy = getSafeGroundY(px, originY, pz)
                        if gy then
                            table.insert(list, Vector3.new(px, gy + standOffset, pz))
                        end
                    end
                end
                -- Additional safe TowerArea points if ring has few hits
                if #list < 4 then
                    local mapFolder = workspace:FindFirstChild("Map")
                    if mapFolder then
                        for _, desc in ipairs(mapFolder:GetDescendants()) do
                            if desc:IsA("BasePart") and desc.Parent and desc.Parent.Name == "TowerArea" and desc.Size.X >= 4 and desc.Size.Z >= 4 then
                                local d = (desc.Position - originPos).Magnitude
                                if d >= 8 and d <= 36 and math.abs(desc.Position.Y - originY) <= 8 then
                                    local gy = getSafeGroundY(desc.Position.X, originY, desc.Position.Z)
                                    if gy then
                                        table.insert(list, Vector3.new(desc.Position.X, gy + standOffset, desc.Position.Z))
                                    end
                                end
                            end
                        end
                    end
                end
                return list
            end

            local candidates = buildCandidates()
            if #candidates == 0 then
                return
            end

            addLog(string.format("Auto-Walk loop started (%d safe waypoints).", #candidates))
            local idx = 1
            while isAlive() and Config.AutoWalkOnStart and not Hub.Recording and isMatchActive() and not Hub.MatchEnded do
                -- Handle character respawn cleanly during match
                local curChar = LocalPlayer.Character
                if curChar ~= char then
                    char = curChar
                    hum = char and char:FindFirstChildOfClass("Humanoid")
                    hrp = char and char:FindFirstChild("HumanoidRootPart")
                    if not (char and hum and hrp) then
                        task.wait(0.2)
                        continue
                    end
                    exc[1] = char
                    walkRayParams.FilterDescendantsInstances = exc
                    standOffset = hum.HipHeight + hrp.Size.Y * 0.5
                    originPos = hrp.Position
                    originY = originPos.Y
                    Hub.WalkOriginPos = originPos
                    candidates = buildCandidates()
                    if #candidates == 0 then
                        break
                    end
                    idx = 1
                end

                local targetPt = candidates[idx]
                idx = (idx % #candidates) + 1

                local walked = tryPathfindTo(targetPt)
                if not walked and isAlive() and Config.AutoWalkOnStart and not Hub.Recording and isMatchActive() and not Hub.MatchEnded and hrp.Parent and hum.Parent then
                    walkSegmentSafe(targetPt, targetPt, 9.0, 9.0, os.clock() + 1.8)
                end
                checkStepProgress()
                task.wait(0.12)
            end

            if hum and hum.Parent and hrp and hrp.Parent then
                pcall(hum.MoveTo, hum, hrp.Position)
            end
        end)

        Hub.AutoWalkRunning = false
    end)
end

local function ensureTookStepThisRound(waitMaxSec)
    if not Config.AutoWalkOnStart then
        return false
    end
    startAutoWalkLoop()
    local deadline = os.clock() + (tonumber(waitMaxSec) or 2.2)
    while isAlive() and Config.AutoWalkOnStart and not Hub.MatchEnded and os.clock() < deadline do
        if Hub.TookStepRound and not Hub.NeedStepRetry then
            return true
        end
        task.wait(0.05)
    end
    return Hub.TookStepRound == true
end
Hub.EnsureTookStepFn = function(forceNeedStep)
    if forceNeedStep then
        return ensureTookStepThisRound(0.8)
    end
    return ensureTookStepThisRound(2.2)
end

local function startPlayback()
    if Hub.Playing then
        return
    end
    if #Hub.MacroSteps == 0 then
        addLog("Cannot play: macro has 0 steps.")
        return
    end
    if Hub.Recording then
        Hub.Recording = false
        addLog("Stopped recording to start playback.")
    end

    Hub.Playing = true
    Hub.PlayToken = Hub.PlayToken + 1
    local myToken = Hub.PlayToken
    Hub.CurrentStepIndex = 0
    table.clear(Hub.SkippedUnits)
    table.clear(Hub.UnitIdToModel)
    table.clear(Hub.ModelToUnitId)

    addLog("Started playback (" .. tostring(#Hub.MacroSteps) .. " steps).")
    uiRefreshStatus()

    spawnTracked(function()
        -- Wait until Voting finishes and Wave >= 1 (or BossRush) actually starts
        while isAlive() and Hub.Playing and Hub.PlayToken == myToken do
            if isMatchActive() then
                break
            end
            task.wait(0.2)
        end

        if isAlive() and Hub.Playing and Hub.PlayToken == myToken and not Hub.MatchEnded and Config.AutoWalkOnStart then
            ensureTookStepThisRound(2.0)
        end

        for i, step in ipairs(Hub.MacroSteps) do
            if not isAlive() or not Hub.Playing or Hub.PlayToken ~= myToken or Hub.MatchEnded then
                break
            end
            Hub.CurrentStepIndex = i
            uiRefreshSteps()
            uiRefreshStatus()

            local ok, err = true, nil
            if step.action == "Place" then
                ok, err = executePlaceStep(step, myToken)
            elseif step.action == "Upgrade" then
                ok, err = executeUpgradeStep(step, myToken)
            elseif step.action == "Target" then
                ok, err = executeTargetStep(step, myToken)
            elseif step.action == "Sell" then
                ok, err = executeSellStep(step, myToken)
            end

            if not ok and Hub.Playing and Hub.PlayToken == myToken then
                addLog(string.format("Step %d halted: %s", i, tostring(err)))
                break
            end
        end

        if Hub.PlayToken == myToken then
            local finishedCleanly = (not Hub.MatchEnded and Hub.Playing)
            Hub.Playing = false
            Hub.CurrentStepIndex = 0
            uiRefreshSteps()
            uiRefreshStatus()
            if finishedCleanly then
                addLog("Macro playback finished all steps.")
            end
        end
    end)
end

-- Game Automation Handlers (Vote, Modifier, Speed, SkipWave, Match End)
local KNOWN_MODIFIER_KEYS = {
    Vengeful = true,
    Reanimation = true,
    PiratesCove = true,
    PartyCrashers = true,
    BiteOf87 = true,
    Phantoms = true,
    HellMode = true,
    Good = true,
    Naughty = true,
}

local function resolveEffectiveVoteArgs()
    local mapKey = tostring(Config.MapKey or "1")
    local nightArg = math.floor(tonumber(Config.NightNum) or 1)
    local diffIdx = math.floor(tonumber(Config.DiffIdx) or 1)
    local vf = getValuesFolder()
    local pg = LocalPlayer:FindFirstChildOfClass("PlayerGui")
    local gs = pg and pg:FindFirstChild("GameSelection")

    local isEndless = vf and vf:FindFirstChild("Endless") and vf.Endless.Value == true
    local isSummer = vf and vf:FindFirstChild("Summer") and vf.Summer.Value == true
    local isMilitary = vf and vf:FindFirstChild("Military") and vf.Military.Value == true
    local isChristmas = vf and vf:FindFirstChild("Christmas") and vf.Christmas.Value == true

    if gs then
        local endlessF = gs:FindFirstChild("EndlessGameSelection")
        local endlessXmasF = gs:FindFirstChild("EndlessChristmassGameSelection")
        local summerF = gs:FindFirstChild("SummerGameSelectionFrame")
        local milF = gs:FindFirstChild("MilitaryGameSelectionFrame")
        local xmasF = gs:FindFirstChild("ChristmasGameSelectionFrame")
        if endlessXmasF and endlessXmasF:IsA("GuiObject") and endlessXmasF.Visible then
            isEndless = true
            isChristmas = true
        elseif endlessF and endlessF:IsA("GuiObject") and endlessF.Visible then
            isEndless = true
        elseif xmasF and xmasF:IsA("GuiObject") and xmasF.Visible then
            isChristmas = true
        elseif summerF and summerF:IsA("GuiObject") and summerF.Visible then
            isSummer = true
        elseif milF and milF:IsA("GuiObject") and milF.Visible then
            isMilitary = true
        end
    end

    if isEndless then
        mapKey = "99"
    elseif isSummer then
        mapKey = "199"
        nightArg = math.clamp(nightArg, 1, 5)
    elseif isMilitary then
        mapKey = "299"
        nightArg = math.clamp(nightArg, 1, 5)
    elseif isChristmas then
        if mapKey == "2" or mapKey == "49_2" then
            mapKey = "49_2"
        else
            mapKey = "49"
        end
        nightArg = math.clamp(nightArg, 1, 5)
        -- Christmas maps only support Easy (1) and Nightmare (5)
        if diffIdx >= 2 and diffIdx <= 4 then
            diffIdx = (diffIdx <= 2) and 1 or 5
        end
    else
        nightArg = math.clamp(nightArg, 1, 6)
    end

    -- Christmas Endless acts map 1..6 -> 49..54 per GameSelection.lcl
    if mapKey == "99" and isChristmas and nightArg >= 1 and nightArg <= 6 then
        nightArg = nightArg + 48
    end

    return mapKey, nightArg, diffIdx
end

local function isVotingScreenOpen()
    if getCurrentWave() > 0 or isBossRushActive() then
        return false
    end
    local pg = LocalPlayer:FindFirstChildOfClass("PlayerGui")
    local gs = pg and pg:FindFirstChild("GameSelection")
    if not gs then
        return false
    end
    if gs:IsA("ScreenGui") and gs.Enabled == false then
        return false
    end
    local waitingFrame = gs:FindFirstChild("WaitingFrame")
    if waitingFrame and waitingFrame:IsA("GuiObject") and waitingFrame.Visible == true then
        return false
    end
    local votesFrame = gs:FindFirstChild("VotesFrame")
    if votesFrame then
        local chosenObj = votesFrame:FindFirstChild("Chosen")
        if chosenObj and chosenObj:IsA("GuiObject") and chosenObj.Visible == true then
            Hub.VotedRound = true
            return false
        end
        local cont = votesFrame:FindFirstChild("Container")
        if cont and cont:FindFirstChild(LocalPlayer.Name) then
            Hub.VotedRound = true
            return false
        end
    end
    return true
end

local function castVoteNow(fromLoop)
    resolveGameDeps(0)
    if not VoteRemote then
        return false, "Vote remote missing"
    end
    local mapKey, nightArg, diffIdx = resolveEffectiveVoteArgs()
    local ok, err = pcall(VoteRemote.FireServer, VoteRemote, mapKey, nightArg, diffIdx)
    if ok then
        -- Match GameSelection.lcl PlayButton UI transition so VotesFrame shows immediately on screen
        local pg = LocalPlayer:FindFirstChildOfClass("PlayerGui")
        local gs = pg and pg:FindFirstChild("GameSelection")
        if gs then
            for _, frameName in ipairs({ "GameSelectionFrame", "SummerGameSelectionFrame", "MilitaryGameSelectionFrame", "ChristmasGameSelectionFrame" }) do
                local f = gs:FindFirstChild(frameName)
                local m = f and f:FindFirstChild("Main")
                if m and m:IsA("GuiObject") then
                    m.Visible = false
                end
            end
            for _, frameName in ipairs({ "EndlessGameSelection", "EndlessChristmassGameSelection" }) do
                local f = gs:FindFirstChild(frameName)
                if f and f:IsA("GuiObject") then
                    f.Visible = false
                end
            end
            local vfFrame = gs:FindFirstChild("VotesFrame")
            if vfFrame and vfFrame:IsA("GuiObject") then
                vfFrame.Visible = true
            end
        end

        local sig = tostring(mapKey) .. ":" .. tostring(nightArg) .. ":" .. tostring(diffIdx)
        local now = os.clock()
        Hub.LastVoteAttemptAt = now
        if (not fromLoop) or sig ~= Hub.LastVoteSignature or (now - (Hub.LastVoteLogAt or 0)) >= 6.0 then
            Hub.LastVoteSignature = sig
            Hub.LastVoteLogAt = now
            addLog(string.format("Voted: Map=%s, Night=%s, Diff=%d", tostring(mapKey), tostring(nightArg), diffIdx))
        end
        return true
    end
    return false, tostring(err)
end

local function pickModifierFromData(data)
    local options = nil
    if type(data) == "table" then
        if type(data.Options) == "table" then
            options = data.Options
        else
            options = data
        end
    elseif ModifiersModule and type(ModifiersModule.GetSet) == "function" then
        local ok, setTbl = pcall(ModifiersModule.GetSet)
        if ok and type(setTbl) == "table" then
            options = setTbl
        end
    end

    if type(options) ~= "table" then
        return nil
    end

    local keys = {}
    for k, v in pairs(options) do
        if type(v) == "string" then
            table.insert(keys, v)
        elseif type(v) == "table" and type(v.Name) == "string" then
            table.insert(keys, v.Name)
        elseif type(k) == "string" then
            table.insert(keys, k)
        end
    end

    if #keys == 0 then
        return nil
    end

    if Config.AutoModifier == "Pick Preferred" and Config.PreferredModifier ~= "First Available" then
        local want = tostring(Config.PreferredModifier)
        local modList = ModifiersModule and ModifiersModule.List
        for _, key in ipairs(keys) do
            local dispName = modList and modList[key] and modList[key].Name
            if key == want or dispName == want then
                return key
            end
        end
    end

    return keys[1]
end

local function tryVoteOpenModifierPrompt(forceImmediate)
    if Config.AutoModifier == "Off" then
        return false
    end
    resolveGameDeps(0)
    if not ModifiersRemote then
        return false
    end
    local pg = LocalPlayer:FindFirstChildOfClass("PlayerGui")
    local top = pg and pg:FindFirstChild("Top")
    local modGui = top and top:FindFirstChild("Modifiers")
    if not (modGui and modGui:IsA("GuiObject") and modGui.Visible == true) then
        Hub.ModifierVotedPrompt = false
        return false
    end
    if Hub.ModifierVotedPrompt and not forceImmediate then
        return false
    end
    local offered = {}
    local cardByKey = {}
    local modList = ModifiersModule and ModifiersModule.List
    for _, ch in ipairs(modGui:GetChildren()) do
        if ch:IsA("GuiObject") and ch.Visible == true and ch:FindFirstChild("Click") ~= nil then
            local titleLbl = ch:FindFirstChild("Title")
            local titleTxt = (titleLbl and titleLbl:IsA("TextLabel")) and tostring(titleLbl.Text or "") or ""
            local cardKey = nil
            if type(modList) == "table" and titleTxt ~= "" then
                if modList[titleTxt] ~= nil then
                    cardKey = titleTxt
                else
                    for k, info in pairs(modList) do
                        if type(info) == "table" and info.Name == titleTxt then
                            cardKey = k
                            break
                        end
                    end
                end
            end
            if not cardKey and (KNOWN_MODIFIER_KEYS[ch.Name] or (type(modList) == "table" and modList[ch.Name] ~= nil)) then
                cardKey = ch.Name
            end
            if cardKey then
                table.insert(offered, cardKey)
                cardByKey[cardKey] = ch
            end
        end
    end
    local chosen = pickModifierFromData(#offered > 0 and offered or nil)
    if chosen then
        Hub.ModifierVotedPrompt = true
        local card = cardByKey[chosen]
        if card and card:FindFirstChild("Click") and type(firesignal) == "function" then
            pcall(firesignal, card.Click.MouseButton1Click)
        end
        pcall(ModifiersRemote.FireServer, ModifiersRemote, chosen)
        addLog("Voted Modifier (open prompt): " .. tostring(chosen))
        return true
    end
    return false
end

local function fireEndButton(btn)
    if not btn then
        return false
    end
    if type(firesignal) == "function" then
        pcall(firesignal, btn.MouseButton1Click)
        pcall(firesignal, btn.Activated)
        return true
    end
    return false
end

local function tryAutoSkipOpenPrompt(forceImmediate)
    if not Config.AutoSkip then
        return false
    end
    resolveGameDeps(0)
    local pg = LocalPlayer:FindFirstChildOfClass("PlayerGui")
    local top = pg and pg:FindFirstChild("Top")
    local skipGui = top and top:FindFirstChild("SkipWave")
    if not (skipGui and skipGui:IsA("GuiObject") and skipGui.Visible == true) then
        return false
    end
    local yesBtn = skipGui:FindFirstChild("Yes")
    if not (yesBtn and yesBtn:IsA("GuiObject") and yesBtn.Visible == true) then
        return false
    end
    local curWave = getCurrentWave()
    if parseHoldWavesSet()[curWave] then
        return false
    end
    local now = os.clock()
    if not forceImmediate then
        if Hub.LastSkipVoteId and Hub.LastSkipHandledVoteId == Hub.LastSkipVoteId then
            return false
        end
        if Hub.LastSkipAttemptWave == curWave and (now - (Hub.LastSkipAttemptAt or 0)) < 2.2 then
            return false
        end
    end
    Hub.LastSkipAttemptWave = curWave
    Hub.LastSkipAttemptAt = now
    if Hub.LastSkipVoteId then
        Hub.LastSkipHandledVoteId = Hub.LastSkipVoteId
    end

    fireEndButton(yesBtn)
    if yesBtn.Visible == true and SkipWaveRemote then
        pcall(SkipWaveRemote.FireServer, SkipWaveRemote, true, Hub.LastSkipVoteId or 1)
    end
    addLog("Auto-skipped Wave " .. tostring(curWave) .. ".")
    return true
end

local function triggerMatchEndAction(immediate)
    local newlyEnded = not Hub.MatchEnded
    Hub.MatchEnded = true
    if newlyEnded then
        stopPlayback("Match ended")
        if Hub.Recording then
            Hub.Recording = false
            addLog("Match ended — recording stopped.")
        end
    end

    if Config.AfterMatch == "Off" then
        return
    end
    if Hub.MatchEndHandling or Hub.MatchEndActed then
        return
    end

    Hub.MatchEndHandling = true
    Hub.MatchEndActed = true

    spawnTracked(function()
        local delaySec = immediate and 0.1 or Config.EndDelaySec
        addLog(string.format("Match finished. Running '%s' in %.1fs...", Config.AfterMatch, delaySec))
        task.wait(delaySec)

        if isAlive() and Hub.MatchEnded and Config.AfterMatch ~= "Off" then
            resolveGameDeps(0)
            local pg = LocalPlayer:FindFirstChildOfClass("PlayerGui")
            local completedGui = pg and pg:FindFirstChild("Completed")
            local paFrame = completedGui and completedGui:FindFirstChild("PlayAgain")
            local endless = isEndlessMatch()

            if Config.AfterMatch == "Play Again" then
                if endless then
                    addLog("Endless mode does not support in-place Play Again; leaving to Lobby.")
                    if paFrame then
                        fireEndButton(paFrame:FindFirstChild("No"))
                    end
                    if LeaveRemote then
                        pcall(LeaveRemote.FireServer, LeaveRemote)
                    elseif PlayAgainRemote then
                        pcall(PlayAgainRemote.FireServer, PlayAgainRemote, false)
                    end
                else
                    local firedBtn = paFrame and paFrame:FindFirstChild("Yes") and fireEndButton(paFrame.Yes)
                    local tpLabel = paFrame and paFrame:FindFirstChild("Teleporting")
                    local tpText = tpLabel and tostring(tpLabel.Text or "") or ""
                    if PlayAgainRemote and (not firedBtn or tpText ~= "Playing again...") then
                        pcall(PlayAgainRemote.FireServer, PlayAgainRemote, true)
                    end
                end
            elseif Config.AfterMatch == "Return to Lobby" then
                if paFrame then
                    fireEndButton(paFrame:FindFirstChild("No"))
                end
                if PlayAgainRemote and not endless then
                    pcall(PlayAgainRemote.FireServer, PlayAgainRemote, false)
                elseif LeaveRemote then
                    pcall(LeaveRemote.FireServer, LeaveRemote)
                elseif PlayAgainRemote then
                    pcall(PlayAgainRemote.FireServer, PlayAgainRemote, false)
                end

                if LeaveRemote then
                    local waitEnd = os.clock() + (endless and 0 or 2.2)
                    while isAlive() and Hub.MatchEnded and Config.AfterMatch == "Return to Lobby" and os.clock() < waitEnd do
                        task.wait(0.25)
                    end
                    if isAlive() and Hub.MatchEnded and Config.AfterMatch == "Return to Lobby" then
                        pcall(LeaveRemote.FireServer, LeaveRemote)
                    end
                end
            end
            Hub.LastMatchEndActionAt = os.clock()
        elseif Config.AfterMatch == "Off" then
            Hub.MatchEndActed = false
        end

        task.wait(0.8)
        Hub.MatchEndHandling = false
    end)
end

local function bindGameRemotes()
    if VoteRemote and VoteRemote:IsA("RemoteEvent") and not Hub.BoundRemotes[VoteRemote] then
        Hub.BoundRemotes[VoteRemote] = true
        trackConn(VoteRemote.OnClientEvent:Connect(function(arg1)
            if not isAlive() then
                return
            end
            if arg1 == "Finished" then
                Hub.VotedRound = true
                addLog("Vote finished — starting round.")
            end
        end))
    end

    if ModifiersRemote and ModifiersRemote:IsA("RemoteEvent") and not Hub.BoundRemotes[ModifiersRemote] then
        Hub.BoundRemotes[ModifiersRemote] = true
        trackConn(ModifiersRemote.OnClientEvent:Connect(function(state, data)
            if not isAlive() or Config.AutoModifier == "Off" then
                return
            end
            if state == "Start" then
                spawnTracked(function()
                    task.wait(0.35)
                    if not isAlive() or Config.AutoModifier == "Off" or Hub.ModifierVotedPrompt then
                        return
                    end
                    local chosen = pickModifierFromData(data)
                    if chosen then
                        Hub.ModifierVotedPrompt = true
                        pcall(ModifiersRemote.FireServer, ModifiersRemote, chosen)
                        addLog("Voted Modifier: " .. tostring(chosen))
                    end
                end)
            end
        end))
    end

    if SkipWaveRemote and SkipWaveRemote:IsA("RemoteEvent") and not Hub.BoundRemotes[SkipWaveRemote] then
        Hub.BoundRemotes[SkipWaveRemote] = true
        trackConn(SkipWaveRemote.OnClientEvent:Connect(function(action, _, voteId)
            if not isAlive() then
                return
            end
            if action == "Prompt" then
                Hub.LastSkipVoteId = voteId
                if not Config.AutoSkip then
                    return
                end
                local curWave = getCurrentWave()
                local holdSet = parseHoldWavesSet()
                if holdSet[curWave] then
                    addLog("Wave " .. tostring(curWave) .. " is in Hold list — skip paused.")
                    return
                end
                spawnTracked(function()
                    task.wait(0.2)
                    local wNow = getCurrentWave()
                    if not isAlive() or not Config.AutoSkip or parseHoldWavesSet()[wNow] then
                        return
                    end
                    if voteId ~= nil and Hub.LastSkipHandledVoteId == voteId then
                        return
                    end
                    if Hub.LastSkipAttemptWave == wNow and (os.clock() - (Hub.LastSkipAttemptAt or 0)) < 2.2 then
                        return
                    end
                    Hub.LastSkipHandledVoteId = voteId
                    Hub.LastSkipAttemptWave = wNow
                    Hub.LastSkipAttemptAt = os.clock()
                    pcall(SkipWaveRemote.FireServer, SkipWaveRemote, true, voteId)
                    addLog("Auto-skipped Wave " .. tostring(wNow) .. ".")
                end)
            end
        end))
    end

    if GameSpeedRemote and GameSpeedRemote:IsA("RemoteEvent") and not Hub.BoundRemotes[GameSpeedRemote] then
        Hub.BoundRemotes[GameSpeedRemote] = true
        trackConn(GameSpeedRemote.OnClientEvent:Connect(function(speedNum)
            if type(speedNum) == "number" then
                Hub.LastObservedSpeed = speedNum
            end
        end))
    end

    if Hub.MaxPlacementRemote and Hub.MaxPlacementRemote:IsA("RemoteEvent") and not Hub.BoundRemotes[Hub.MaxPlacementRemote] then
        Hub.BoundRemotes[Hub.MaxPlacementRemote] = true
        trackConn(Hub.MaxPlacementRemote.OnClientEvent:Connect(function(_, errMsg)
            if not isAlive() or type(errMsg) ~= "string" or errMsg == "" then
                return
            end
            local lowerMsg = errMsg:lower()
            if lowerMsg:find("step", 1, true) then
                Hub.TookStepRound = false
                Hub.NeedStepRetry = true
            end
            local now = os.clock()
            if Hub.LastPlacementWarnMsg ~= errMsg or (now - (Hub.LastPlacementWarnAt or 0)) >= 4.0 then
                Hub.LastPlacementWarnMsg = errMsg
                Hub.LastPlacementWarnAt = now
                addLog("Game placement warning: " .. errMsg)
            end
        end))
    end

    if CompletedRemote and CompletedRemote:IsA("RemoteEvent") and not Hub.BoundRemotes[CompletedRemote] then
        Hub.BoundRemotes[CompletedRemote] = true
        trackConn(CompletedRemote.OnClientEvent:Connect(function(statusArg)
            if not isAlive() then
                return
            end
            if statusArg == true or statusArg == false then
                triggerMatchEndAction(false)
            end
        end))
    end
end

bindGameRemotes()

-- Clean Dark Palette UI (scoped inside initUI so main chunk stays far below Luau's 200 local register limit)
local UI = {
    Pages = {},
}

local function initUI()
local C = {
    Bg = Color3.fromRGB(16, 18, 25),
    Top = Color3.fromRGB(22, 25, 34),
    Card = Color3.fromRGB(23, 27, 37),
    Row = Color3.fromRGB(30, 35, 48),
    Stroke = Color3.fromRGB(46, 54, 74),
    Text = Color3.fromRGB(236, 240, 248),
    Sub = Color3.fromRGB(148, 160, 184),
    Muted = Color3.fromRGB(108, 120, 144),
    Accent = Color3.fromRGB(59, 130, 246),
    Green = Color3.fromRGB(34, 197, 94),
    Red = Color3.fromRGB(239, 68, 68),
    Amber = Color3.fromRGB(245, 158, 11),
}

local function addCorner(obj, r)
    local uc = Instance.new("UICorner")
    uc.CornerRadius = UDim.new(0, r or 6)
    uc.Parent = obj
    return uc
end

local function addStroke(obj, col, thick)
    local us = Instance.new("UIStroke")
    us.Color = col or C.Stroke
    us.Thickness = thick or 1
    us.ApplyStrokeMode = Enum.ApplyStrokeMode.Border
    us.Parent = obj
    return us
end

local function makeDraggable(handle, target, onEnd, onClickIfNoDrag)
    local dragging = false
    local dragInput = nil
    local startPos = nil
    local startTargetPos = nil
    local maxMoveSq = 0

    trackConn(handle.InputBegan:Connect(function(input)
        if input.UserInputType == Enum.UserInputType.MouseButton1 or input.UserInputType == Enum.UserInputType.Touch then
            dragging = true
            dragInput = input
            startPos = input.Position
            startTargetPos = target.Position
            maxMoveSq = 0
        end
    end))

    trackConn(UserInputService.InputChanged:Connect(function(input)
        if not dragging then
            return
        end
        if input == dragInput or input.UserInputType == Enum.UserInputType.MouseMovement then
            local delta = input.Position - startPos
            local dSq = delta.X * delta.X + delta.Y * delta.Y
            if dSq > maxMoveSq then
                maxMoveSq = dSq
            end
            target.Position = UDim2.new(
                startTargetPos.X.Scale,
                startTargetPos.X.Offset + delta.X,
                startTargetPos.Y.Scale,
                startTargetPos.Y.Offset + delta.Y
            )
        end
    end))

    trackConn(UserInputService.InputEnded:Connect(function(input)
        if dragging and (input == dragInput or input.UserInputType == Enum.UserInputType.MouseButton1 or input.UserInputType == Enum.UserInputType.Touch) then
            dragging = false
            dragInput = nil
            if maxMoveSq <= 36 then
                if onClickIfNoDrag then
                    onClickIfNoDrag()
                end
            elseif onEnd then
                onEnd(target.Position)
            end
        end
    end))
end

local function attachScreenGui(sg)
    if type(gethui) == "function" then
        local ok, hui = pcall(gethui)
        if ok and typeof(hui) == "Instance" then
            local okP = pcall(function()
                sg.Parent = hui
            end)
            if okP and sg.Parent == hui then
                return hui
            end
        end
    end
    local okCore, coreGui = pcall(function()
        return game:GetService("CoreGui")
    end)
    if okCore and coreGui then
        local okP = pcall(function()
            sg.Parent = coreGui
        end)
        if okP and sg.Parent == coreGui then
            return coreGui
        end
    end
    local pg = LocalPlayer:WaitForChild("PlayerGui", 10)
    if pg then
        sg.Parent = pg
    end
    return pg
end

local function buildWindow()
    local guiContainers = { LocalPlayer:FindFirstChildOfClass("PlayerGui") }
    if type(gethui) == "function" then
        local ok, hui = pcall(gethui)
        if ok and typeof(hui) == "Instance" then
            table.insert(guiContainers, hui)
        end
    end
    pcall(function()
        table.insert(guiContainers, game:GetService("CoreGui"))
    end)
    for _, container in ipairs(guiContainers) do
        if container then
            for _, child in ipairs(container:GetChildren()) do
                if child:IsA("ScreenGui") and child.Name == GUI_NAME then
                    pcall(function()
                        child:Destroy()
                    end)
                end
            end
        end
    end

    local ScreenGui = Instance.new("ScreenGui")
    ScreenGui.Name = GUI_NAME
    ScreenGui.ResetOnSpawn = false
    ScreenGui.Enabled = true
    ScreenGui.DisplayOrder = 999
    ScreenGui.ZIndexBehavior = Enum.ZIndexBehavior.Sibling
    ScreenGui.IgnoreGuiInset = false
    attachScreenGui(ScreenGui)
    table.insert(Hub.DestroyTargets, ScreenGui)

    local uiScale = Instance.new("UIScale")
    uiScale.Scale = 1
    uiScale.Parent = ScreenGui

    local function getViewportBounds(targetW, targetH)
        local cam = workspace.CurrentCamera
        local vp = cam and cam.ViewportSize or Vector2.new(1280, 720)
        if vp.X < 300 or vp.Y < 300 then
            vp = Vector2.new(1280, 720)
        end
        local s = math.max(0.5, uiScale.Scale)
        local uw = vp.X / s
        local uh = vp.Y / s
        local maxX = math.max(8, math.floor(uw - targetW - 8))
        local maxY = math.max(36, math.floor(uh - targetH - 8))
        return uw, uh, maxX, maxY
    end

    local WIN_W = 432
    local WIN_H = 540

    local function updateResponsiveScale()
        local cam = workspace.CurrentCamera
        if not cam then
            return
        end
        local vp = cam.ViewportSize
        if vp.X < 300 or vp.Y < 300 then
            uiScale.Scale = 1
            return
        end
        uiScale.Scale = math.clamp(math.min(vp.X / 1280, vp.Y / 720), 0.72, 1.05)
    end
    updateResponsiveScale()
    if workspace.CurrentCamera then
        trackConn(workspace.CurrentCamera:GetPropertyChangedSignal("ViewportSize"):Connect(updateResponsiveScale))
    end

    local uw, uh, maxX, maxY = getViewportBounds(WIN_W, WIN_H)
    local defX = math.max(8, math.floor((uw - WIN_W) * 0.5))
    local defY = math.max(36, math.floor((uh - WIN_H) * 0.5))
    local startX, startY = defX, defY
    if type(Config.WindowX) == "number" and type(Config.WindowY) == "number"
        and Config.WindowX >= 0 and Config.WindowX <= maxX
        and Config.WindowY >= 0 and Config.WindowY <= maxY
    then
        startX = math.floor(Config.WindowX)
        startY = math.floor(Config.WindowY)
    else
        Config.WindowX = defX
        Config.WindowY = defY
        saveInGameConfig()
    end

    local MainFrame = Instance.new("Frame")
    MainFrame.Name = "Main"
    MainFrame.Visible = true
    MainFrame.Size = UDim2.fromOffset(WIN_W, WIN_H)
    MainFrame.Position = UDim2.fromOffset(startX, startY)
    MainFrame.BackgroundColor3 = C.Bg
    MainFrame.BorderSizePixel = 0
    MainFrame.ClipsDescendants = true
    MainFrame.Parent = ScreenGui
    addCorner(MainFrame, 9)
    addStroke(MainFrame, C.Stroke, 1)
    UI.MainFrame = MainFrame

    -- Draggable Minimized Pill (only restores on genuine click without drag)
    local MiniPill = Instance.new("TextButton")
    MiniPill.Name = "MiniPill"
    MiniPill.Size = UDim2.fromOffset(230, 32)
    MiniPill.Position = UDim2.fromOffset(18, 74)
    MiniPill.BackgroundColor3 = C.Top
    MiniPill.TextColor3 = C.Text
    MiniPill.Font = Enum.Font.GothamMedium
    MiniPill.TextSize = 12
    MiniPill.Text = "FNTD Hub • Idle"
    MiniPill.Visible = false
    MiniPill.AutoButtonColor = false
    MiniPill.Parent = ScreenGui
    addCorner(MiniPill, 16)
    addStroke(MiniPill, C.Accent, 1)
    UI.MiniPill = MiniPill

    makeDraggable(MiniPill, MiniPill, function(pos)
        local _, _, mx, my = getViewportBounds(230, 32)
        MiniPill.Position = UDim2.fromOffset(math.clamp(pos.X.Offset, 8, mx), math.clamp(pos.Y.Offset, 36, my))
    end, function()
        Hub.Minimized = false
        MiniPill.Visible = false
        MainFrame.Visible = true
    end)

    -- Header Bar
    local Header = Instance.new("Frame")
    Header.Size = UDim2.new(1, 0, 0, 38)
    Header.BackgroundColor3 = C.Top
    Header.BorderSizePixel = 0
    Header.Parent = MainFrame

    local HeaderLine = Instance.new("Frame")
    HeaderLine.Size = UDim2.new(1, 0, 0, 1)
    HeaderLine.Position = UDim2.new(0, 0, 1, -1)
    HeaderLine.BackgroundColor3 = C.Stroke
    HeaderLine.BorderSizePixel = 0
    HeaderLine.Parent = Header

    local TitleLabel = Instance.new("TextLabel")
    TitleLabel.Size = UDim2.new(0, 145, 1, 0)
    TitleLabel.Position = UDim2.fromOffset(12, 0)
    TitleLabel.BackgroundTransparency = 1
    TitleLabel.Font = Enum.Font.GothamBold
    TitleLabel.TextSize = 13
    TitleLabel.TextColor3 = C.Text
    TitleLabel.TextXAlignment = Enum.TextXAlignment.Left
    TitleLabel.Text = "FNTD • Match Hub"
    TitleLabel.Parent = Header

    local LivePillLabel = Instance.new("TextLabel")
    LivePillLabel.Size = UDim2.new(1, -272, 0, 22)
    LivePillLabel.Position = UDim2.new(0, 158, 0.5, -11)
    LivePillLabel.BackgroundColor3 = C.Row
    LivePillLabel.Font = Enum.Font.GothamBold
    LivePillLabel.TextSize = 11
    LivePillLabel.TextColor3 = C.Sub
    LivePillLabel.Text = "W 0/15 • 1x • $0"
    LivePillLabel.Parent = Header
    addCorner(LivePillLabel, 11)
    addStroke(LivePillLabel, C.Stroke, 1)
    UI.LivePillLabel = LivePillLabel

    local MinBtn = Instance.new("TextButton")
    MinBtn.Size = UDim2.fromOffset(30, 24)
    MinBtn.Position = UDim2.new(1, -104, 0.5, -12)
    MinBtn.BackgroundColor3 = C.Row
    MinBtn.Text = "-"
    MinBtn.Font = Enum.Font.GothamBold
    MinBtn.TextSize = 14
    MinBtn.TextColor3 = C.Text
    MinBtn.Parent = Header
    addCorner(MinBtn, 5)
    addStroke(MinBtn, C.Stroke, 1)

    local UnloadBtn = Instance.new("TextButton")
    UnloadBtn.Size = UDim2.fromOffset(62, 24)
    UnloadBtn.Position = UDim2.new(1, -70, 0.5, -12)
    UnloadBtn.BackgroundColor3 = Color3.fromRGB(68, 28, 32)
    UnloadBtn.Text = "Unload"
    UnloadBtn.Font = Enum.Font.GothamBold
    UnloadBtn.TextSize = 11
    UnloadBtn.TextColor3 = Color3.fromRGB(252, 165, 165)
    UnloadBtn.Parent = Header
    addCorner(UnloadBtn, 5)
    addStroke(UnloadBtn, Color3.fromRGB(127, 45, 50), 1)
    UI.UnloadBtn = UnloadBtn

    makeDraggable(Header, MainFrame, function(pos)
        local _, _, mx, my = getViewportBounds(WIN_W, WIN_H)
        local cx = math.clamp(math.floor(pos.X.Offset), 8, mx)
        local cy = math.clamp(math.floor(pos.Y.Offset), 36, my)
        MainFrame.Position = UDim2.fromOffset(cx, cy)
        Config.WindowX = cx
        Config.WindowY = cy
        saveInGameConfig()
    end)

    trackConn(MinBtn.MouseButton1Click:Connect(function()
        Hub.Minimized = true
        MainFrame.Visible = false
        MiniPill.Visible = true
    end))

    -- Segmented Navigation Bar
    local TabBar = Instance.new("Frame")
    TabBar.Size = UDim2.new(1, -24, 0, 32)
    TabBar.Position = UDim2.fromOffset(12, 46)
    TabBar.BackgroundColor3 = C.Card
    TabBar.BorderSizePixel = 0
    TabBar.Parent = MainFrame
    addCorner(TabBar, 7)
    addStroke(TabBar, C.Stroke, 1)

    local TabBarLayout = Instance.new("UIListLayout")
    TabBarLayout.FillDirection = Enum.FillDirection.Horizontal
    TabBarLayout.Padding = UDim.new(0, 4)
    TabBarLayout.HorizontalAlignment = Enum.HorizontalAlignment.Center
    TabBarLayout.VerticalAlignment = Enum.VerticalAlignment.Center
    TabBarLayout.Parent = TabBar

    local PagesContainer = Instance.new("Frame")
    PagesContainer.Size = UDim2.new(1, 0, 1, -110)
    PagesContainer.Position = UDim2.fromOffset(0, 84)
    PagesContainer.BackgroundTransparency = 1
    PagesContainer.Parent = MainFrame

    -- Footer Status Bar
    local Footer = Instance.new("Frame")
    Footer.Size = UDim2.new(1, 0, 0, 26)
    Footer.Position = UDim2.new(0, 0, 1, -26)
    Footer.BackgroundColor3 = C.Top
    Footer.BorderSizePixel = 0
    Footer.Parent = MainFrame

    local FooterLine = Instance.new("Frame")
    FooterLine.Size = UDim2.new(1, 0, 0, 1)
    FooterLine.BackgroundColor3 = C.Stroke
    FooterLine.BorderSizePixel = 0
    FooterLine.Parent = Footer

    local FooterLabel = Instance.new("TextLabel")
    FooterLabel.Size = UDim2.new(1, -20, 1, 0)
    FooterLabel.Position = UDim2.fromOffset(10, 0)
    FooterLabel.BackgroundTransparency = 1
    FooterLabel.Font = Enum.Font.GothamMedium
    FooterLabel.TextSize = 11
    FooterLabel.TextColor3 = C.Sub
    FooterLabel.TextXAlignment = Enum.TextXAlignment.Left
    FooterLabel.TextTruncate = Enum.TextTruncate.AtEnd
    FooterLabel.Text = "Ready."
    FooterLabel.Parent = Footer
    UI.FooterLabel = FooterLabel

    local tabPages = {}
    local tabButtons = {}

    local function createTabPage(tabName)
        local btn = Instance.new("TextButton")
        btn.Size = UDim2.new(0.333, -6, 0, 24)
        btn.BackgroundColor3 = C.Top
        btn.Font = Enum.Font.GothamBold
        btn.TextSize = 12
        btn.TextColor3 = C.Sub
        btn.Text = tabName
        btn.AutoButtonColor = false
        btn.Parent = TabBar
        addCorner(btn, 5)

        local page = Instance.new("ScrollingFrame")
        page.Name = tabName .. "Page"
        page.Size = UDim2.fromScale(1, 1)
        page.BackgroundTransparency = 1
        page.BorderSizePixel = 0
        page.ScrollBarThickness = 4
        page.ScrollBarImageColor3 = C.Stroke
        page.CanvasSize = UDim2.fromOffset(0, 0)
        page.AutomaticCanvasSize = Enum.AutomaticSize.Y
        page.Visible = false
        page.Parent = PagesContainer

        local pad = Instance.new("UIPadding")
        pad.PaddingLeft = UDim.new(0, 12)
        pad.PaddingRight = UDim.new(0, 12)
        pad.PaddingTop = UDim.new(0, 4)
        pad.PaddingBottom = UDim.new(0, 10)
        pad.Parent = page

        local lay = Instance.new("UIListLayout")
        lay.SortOrder = Enum.SortOrder.LayoutOrder
        lay.Padding = UDim.new(0, 8)
        lay.Parent = page

        tabButtons[tabName] = btn
        tabPages[tabName] = page

        trackConn(btn.MouseButton1Click:Connect(function()
            Hub.ActiveTab = tabName
            for name, p in pairs(tabPages) do
                local active = (name == tabName)
                p.Visible = active
                tabButtons[name].BackgroundColor3 = active and C.Accent or C.Top
                tabButtons[name].TextColor3 = active and Color3.new(1, 1, 1) or C.Sub
            end
        end))

        return page
    end

    UI.Pages.Macro = createTabPage("Macro")
    UI.Pages.Match = createTabPage("Match")
    UI.Pages.Configs = createTabPage("Configs")

    tabPages["Macro"].Visible = true
    tabButtons["Macro"].BackgroundColor3 = C.Accent
    tabButtons["Macro"].TextColor3 = Color3.new(1, 1, 1)
end

-- Shared UI Component Helpers
local cardOrder = 0
local function createCard(parentPage, titleText)
    cardOrder = cardOrder + 1
    local card = Instance.new("Frame")
    card.LayoutOrder = cardOrder
    card.Size = UDim2.new(1, 0, 0, 0)
    card.AutomaticSize = Enum.AutomaticSize.Y
    card.BackgroundColor3 = C.Card
    card.BorderSizePixel = 0
    card.Parent = parentPage
    addCorner(card, 7)
    addStroke(card, C.Stroke, 1)

    local pad = Instance.new("UIPadding")
    pad.PaddingTop = UDim.new(0, 8)
    pad.PaddingBottom = UDim.new(0, 8)
    pad.PaddingLeft = UDim.new(0, 10)
    pad.PaddingRight = UDim.new(0, 10)
    pad.Parent = card

    local lay = Instance.new("UIListLayout")
    lay.SortOrder = Enum.SortOrder.LayoutOrder
    lay.Padding = UDim.new(0, 6)
    lay.Parent = card

    if titleText then
        local hdr = Instance.new("TextLabel")
        hdr.LayoutOrder = 0
        hdr.Size = UDim2.new(1, 0, 0, 16)
        hdr.BackgroundTransparency = 1
        hdr.Font = Enum.Font.GothamBold
        hdr.TextSize = 11
        hdr.TextColor3 = C.Muted
        hdr.TextXAlignment = Enum.TextXAlignment.Left
        hdr.Text = string.upper(titleText)
        hdr.Parent = card
    end

    return card
end

local function addCheckRow(parent, labelText, initialState, onChanged, accentCol)
    local state = (initialState == true)
    local row = Instance.new("TextButton")
    row.Size = UDim2.new(1, 0, 0, 30)
    row.BackgroundColor3 = C.Row
    row.AutoButtonColor = false
    row.Text = ""
    row.Parent = parent
    addCorner(row, 6)
    local st = addStroke(row, C.Stroke, 1)

    local lbl = Instance.new("TextLabel")
    lbl.Size = UDim2.new(1, -44, 1, 0)
    lbl.Position = UDim2.fromOffset(10, 0)
    lbl.BackgroundTransparency = 1
    lbl.Font = Enum.Font.GothamMedium
    lbl.TextSize = 12
    lbl.TextColor3 = C.Text
    lbl.TextXAlignment = Enum.TextXAlignment.Left
    lbl.Text = labelText
    lbl.Parent = row

    local box = Instance.new("Frame")
    box.Size = UDim2.fromOffset(20, 20)
    box.Position = UDim2.new(1, -28, 0.5, -10)
    box.BorderSizePixel = 0
    box.Parent = row
    addCorner(box, 5)
    local boxStroke = addStroke(box, C.Stroke, 1)

    local mark = Instance.new("TextLabel")
    mark.Size = UDim2.fromScale(1, 1)
    mark.BackgroundTransparency = 1
    mark.Font = Enum.Font.GothamBold
    mark.TextSize = 13
    mark.TextColor3 = Color3.new(1, 1, 1)
    mark.Parent = box

    local function render()
        local activeCol = accentCol or C.Green
        if state then
            box.BackgroundColor3 = activeCol
            boxStroke.Color = activeCol
            mark.Text = "✓"
            st.Color = Color3.fromRGB(56, 72, 98)
        else
            box.BackgroundColor3 = C.Bg
            boxStroke.Color = C.Stroke
            mark.Text = ""
            st.Color = C.Stroke
        end
    end
    render()

    trackConn(row.MouseButton1Click:Connect(function()
        state = not state
        render()
        if onChanged then
            onChanged(state)
        end
    end))

    return {
        SetState = function(v)
            state = (v == true)
            render()
        end,
    }
end

local function addCycleRow(parent, labelText, items, getLabelFn, matchFn, onSelect)
    local idx = 1
    for i, item in ipairs(items) do
        if matchFn(item) then
            idx = i
            break
        end
    end

    local row = Instance.new("Frame")
    row.Size = UDim2.new(1, 0, 0, 30)
    row.BackgroundColor3 = C.Row
    row.BorderSizePixel = 0
    row.Parent = parent
    addCorner(row, 6)
    addStroke(row, C.Stroke, 1)

    local lbl = Instance.new("TextLabel")
    lbl.Size = UDim2.new(0.45, 0, 1, 0)
    lbl.Position = UDim2.fromOffset(10, 0)
    lbl.BackgroundTransparency = 1
    lbl.Font = Enum.Font.GothamMedium
    lbl.TextSize = 12
    lbl.TextColor3 = C.Text
    lbl.TextXAlignment = Enum.TextXAlignment.Left
    lbl.Text = labelText
    lbl.Parent = row

    local btn = Instance.new("TextButton")
    btn.Size = UDim2.new(0.52, -8, 0, 22)
    btn.Position = UDim2.new(0.48, 0, 0.5, -11)
    btn.BackgroundColor3 = C.Top
    btn.Font = Enum.Font.GothamBold
    btn.TextSize = 11
    btn.TextColor3 = C.Accent
    btn.TextTruncate = Enum.TextTruncate.AtEnd
    btn.Text = getLabelFn(items[idx])
    btn.Parent = row
    addCorner(btn, 5)
    addStroke(btn, C.Stroke, 1)

    trackConn(btn.MouseButton1Click:Connect(function()
        idx = (idx % #items) + 1
        local chosen = items[idx]
        btn.Text = getLabelFn(chosen)
        if onSelect then
            onSelect(chosen)
        end
    end))
end

local function addStepperRow(parent, labelText, minVal, maxVal, stepVal, initialVal, formatFn, onChanged)
    local val = math.clamp(initialVal, minVal, maxVal)

    local row = Instance.new("Frame")
    row.Size = UDim2.new(1, 0, 0, 30)
    row.BackgroundColor3 = C.Row
    row.BorderSizePixel = 0
    row.Parent = parent
    addCorner(row, 6)
    addStroke(row, C.Stroke, 1)

    local lbl = Instance.new("TextLabel")
    lbl.Size = UDim2.new(0.52, 0, 1, 0)
    lbl.Position = UDim2.fromOffset(10, 0)
    lbl.BackgroundTransparency = 1
    lbl.Font = Enum.Font.GothamMedium
    lbl.TextSize = 12
    lbl.TextColor3 = C.Text
    lbl.TextXAlignment = Enum.TextXAlignment.Left
    lbl.Text = labelText
    lbl.Parent = row

    local minus = Instance.new("TextButton")
    minus.Size = UDim2.fromOffset(24, 22)
    minus.Position = UDim2.new(1, -96, 0.5, -11)
    minus.BackgroundColor3 = C.Top
    minus.Text = "-"
    minus.Font = Enum.Font.GothamBold
    minus.TextSize = 13
    minus.TextColor3 = C.Text
    minus.Parent = row
    addCorner(minus, 4)
    addStroke(minus, C.Stroke, 1)

    local read = Instance.new("TextLabel")
    read.Size = UDim2.fromOffset(44, 22)
    read.Position = UDim2.new(1, -70, 0.5, -11)
    read.BackgroundTransparency = 1
    read.Font = Enum.Font.GothamBold
    read.TextSize = 11
    read.TextColor3 = C.Text
    read.Text = formatFn(val)
    read.Parent = row

    local plus = Instance.new("TextButton")
    plus.Size = UDim2.fromOffset(24, 22)
    plus.Position = UDim2.new(1, -28, 0.5, -11)
    plus.BackgroundColor3 = C.Top
    plus.Text = "+"
    plus.Font = Enum.Font.GothamBold
    plus.TextSize = 13
    plus.TextColor3 = C.Text
    plus.Parent = row
    addCorner(plus, 4)
    addStroke(plus, C.Stroke, 1)

    local function apply(newV)
        val = math.clamp(math.floor(newV * 100 + 0.5) / 100, minVal, maxVal)
        read.Text = formatFn(val)
        if onChanged then
            onChanged(val)
        end
    end

    trackConn(minus.MouseButton1Click:Connect(function()
        apply(val - stepVal)
    end))
    trackConn(plus.MouseButton1Click:Connect(function()
        apply(val + stepVal)
    end))
end

local function addTextInputRow(parent, labelText, placeholder, initialText, onChanged)
    local row = Instance.new("Frame")
    row.Size = UDim2.new(1, 0, 0, 30)
    row.BackgroundColor3 = C.Row
    row.BorderSizePixel = 0
    row.Parent = parent
    addCorner(row, 6)
    addStroke(row, C.Stroke, 1)

    local lbl = Instance.new("TextLabel")
    lbl.Size = UDim2.new(0.44, 0, 1, 0)
    lbl.Position = UDim2.fromOffset(10, 0)
    lbl.BackgroundTransparency = 1
    lbl.Font = Enum.Font.GothamMedium
    lbl.TextSize = 12
    lbl.TextColor3 = C.Text
    lbl.TextXAlignment = Enum.TextXAlignment.Left
    lbl.Text = labelText
    lbl.Parent = row

    local box = Instance.new("TextBox")
    box.Size = UDim2.new(0.52, -8, 0, 22)
    box.Position = UDim2.new(0.48, 0, 0.5, -11)
    box.BackgroundColor3 = C.Bg
    box.Font = Enum.Font.GothamMedium
    box.TextSize = 11
    box.TextColor3 = C.Text
    box.PlaceholderText = placeholder or ""
    box.PlaceholderColor3 = C.Muted
    box.ClearTextOnFocus = false
    box.Text = tostring(initialText or "")
    box.Parent = row
    addCorner(box, 5)
    addStroke(box, C.Stroke, 1)

    trackConn(box.FocusLost:Connect(function()
        if onChanged then
            onChanged(box.Text)
        end
    end))

    return box
end

local function addSliderRow(parent, labelText, minVal, maxVal, initialVal, formatFn, onChanged)
    local val = math.clamp(math.floor((tonumber(initialVal) or minVal) + 0.5), minVal, maxVal)

    local row = Instance.new("Frame")
    row.Size = UDim2.new(1, 0, 0, 44)
    row.BackgroundColor3 = C.Row
    row.BorderSizePixel = 0
    row.Parent = parent
    addCorner(row, 6)
    addStroke(row, C.Stroke, 1)

    local lbl = Instance.new("TextLabel")
    lbl.Size = UDim2.new(0.7, 0, 0, 20)
    lbl.Position = UDim2.fromOffset(10, 2)
    lbl.BackgroundTransparency = 1
    lbl.Font = Enum.Font.GothamMedium
    lbl.TextSize = 11
    lbl.TextColor3 = C.Text
    lbl.TextXAlignment = Enum.TextXAlignment.Left
    lbl.Text = labelText
    lbl.Parent = row

    local read = Instance.new("TextLabel")
    read.Size = UDim2.new(0.28, -10, 0, 20)
    read.Position = UDim2.new(0.72, 0, 0, 2)
    read.BackgroundTransparency = 1
    read.Font = Enum.Font.GothamBold
    read.TextSize = 11
    read.TextColor3 = C.Accent
    read.TextXAlignment = Enum.TextXAlignment.Right
    read.Text = formatFn(val)
    read.Parent = row

    local track = Instance.new("Frame")
    track.Size = UDim2.new(1, -20, 0, 10)
    track.Position = UDim2.fromOffset(10, 26)
    track.BackgroundColor3 = C.Bg
    track.BorderSizePixel = 0
    track.Parent = row
    addCorner(track, 5)
    addStroke(track, C.Stroke, 1)

    local fill = Instance.new("Frame")
    fill.Size = UDim2.new((val - minVal) / math.max(1, maxVal - minVal), 0, 1, 0)
    fill.BackgroundColor3 = C.Accent
    fill.BorderSizePixel = 0
    fill.Parent = track
    addCorner(fill, 5)

    local knob = Instance.new("Frame")
    knob.Size = UDim2.fromOffset(12, 14)
    knob.AnchorPoint = Vector2.new(0.5, 0.5)
    knob.Position = UDim2.new((val - minVal) / math.max(1, maxVal - minVal), 0, 0.5, 0)
    knob.BackgroundColor3 = Color3.new(1, 1, 1)
    knob.BorderSizePixel = 0
    knob.Parent = track
    addCorner(knob, 7)

    local dragging = false
    local function setFromX(absX)
        local w = math.max(1, track.AbsoluteSize.X)
        local alpha = math.clamp((absX - track.AbsolutePosition.X) / w, 0, 1)
        local newV = math.clamp(math.floor(minVal + alpha * (maxVal - minVal) + 0.5), minVal, maxVal)
        local frac = (newV - minVal) / math.max(1, maxVal - minVal)
        fill.Size = UDim2.new(frac, 0, 1, 0)
        knob.Position = UDim2.new(frac, 0, 0.5, 0)
        read.Text = formatFn(newV)
        if newV ~= val then
            val = newV
            if onChanged then
                onChanged(val)
            end
        end
    end

    trackConn(track.InputBegan:Connect(function(inp)
        if inp.UserInputType == Enum.UserInputType.MouseButton1 or inp.UserInputType == Enum.UserInputType.Touch then
            dragging = true
            setFromX(inp.Position.X)
        end
    end))
    trackConn(UserInputService.InputChanged:Connect(function(inp)
        if dragging and (inp.UserInputType == Enum.UserInputType.MouseMovement or inp.UserInputType == Enum.UserInputType.Touch) then
            setFromX(inp.Position.X)
        end
    end))
    trackConn(UserInputService.InputEnded:Connect(function(inp)
        if dragging and (inp.UserInputType == Enum.UserInputType.MouseButton1 or inp.UserInputType == Enum.UserInputType.Touch) then
            dragging = false
        end
    end))
end

-- ==================== TAB 1: MACRO ====================
local function buildMacroTab(MacroPage)
    local MacroCtrlCard = createCard(MacroPage, "Macro Control")

    local MacroInfoLabel = Instance.new("TextLabel")
    MacroInfoLabel.Size = UDim2.new(1, 0, 0, 18)
    MacroInfoLabel.BackgroundTransparency = 1
    MacroInfoLabel.Font = Enum.Font.GothamBold
    MacroInfoLabel.TextSize = 12
    MacroInfoLabel.TextColor3 = C.Text
    MacroInfoLabel.TextXAlignment = Enum.TextXAlignment.Left
    MacroInfoLabel.TextTruncate = Enum.TextTruncate.AtEnd
    MacroInfoLabel.Text = "Macro: default (0 steps) • Idle"
    MacroInfoLabel.Parent = MacroCtrlCard
    UI.MacroInfoLabel = MacroInfoLabel

    -- Primary Control Buttons (Play/Stop, Record/Stop, Clear)
    local MacroBtnRow = Instance.new("Frame")
    MacroBtnRow.Size = UDim2.new(1, 0, 0, 30)
    MacroBtnRow.BackgroundTransparency = 1
    MacroBtnRow.Parent = MacroCtrlCard

    local MacroBtnLayout = Instance.new("UIListLayout")
    MacroBtnLayout.FillDirection = Enum.FillDirection.Horizontal
    MacroBtnLayout.Padding = UDim.new(0, 6)
    MacroBtnLayout.Parent = MacroBtnRow

    local PlayBtn = Instance.new("TextButton")
    PlayBtn.Size = UDim2.new(0.36, -4, 1, 0)
    PlayBtn.BackgroundColor3 = Color3.fromRGB(22, 101, 52)
    PlayBtn.Font = Enum.Font.GothamBold
    PlayBtn.TextSize = 12
    PlayBtn.TextColor3 = Color3.new(1, 1, 1)
    PlayBtn.Text = "Play Macro"
    PlayBtn.Parent = MacroBtnRow
    addCorner(PlayBtn, 6)
    addStroke(PlayBtn, C.Green, 1)
    UI.PlayBtn = PlayBtn

    local RecBtn = Instance.new("TextButton")
    RecBtn.Size = UDim2.new(0.38, -4, 1, 0)
    RecBtn.BackgroundColor3 = C.Row
    RecBtn.Font = Enum.Font.GothamBold
    RecBtn.TextSize = 12
    RecBtn.TextColor3 = C.Text
    RecBtn.Text = "Record"
    RecBtn.Parent = MacroBtnRow
    addCorner(RecBtn, 6)
    local RecStroke = addStroke(RecBtn, C.Stroke, 1)
    UI.RecBtn = RecBtn
    UI.RecStroke = RecStroke

local ClearBtn = Instance.new("TextButton")
ClearBtn.Size = UDim2.new(0.26, -2, 1, 0)
ClearBtn.BackgroundColor3 = C.Row
ClearBtn.Font = Enum.Font.GothamBold
ClearBtn.TextSize = 12
ClearBtn.TextColor3 = Color3.fromRGB(252, 165, 165)
ClearBtn.Text = "Clear"
ClearBtn.Parent = MacroBtnRow
addCorner(ClearBtn, 6)
addStroke(ClearBtn, Color3.fromRGB(127, 45, 50), 1)

trackConn(PlayBtn.MouseButton1Click:Connect(function()
    if Hub.Playing then
        Hub.AutoPlayAttemptedRound = true
        stopPlayback("User clicked Stop")
    else
        startPlayback()
    end
end))

trackConn(RecBtn.MouseButton1Click:Connect(function()
    if Hub.Playing then
        stopPlayback("Switched to recording")
    end
    Hub.Recording = not Hub.Recording
    if Hub.Recording then
        if #Hub.MacroSteps == 0 then
            snapshotExistingTowersForRecording()
            addLog("Recording started (" .. tostring(#Hub.MacroSteps) .. " base steps).")
        else
            addLog("Recording appended to " .. tostring(#Hub.MacroSteps) .. " existing steps (press Clear first for a fresh macro).")
        end
    else
        addLog("Recording stopped (" .. tostring(#Hub.MacroSteps) .. " steps recorded).")
    end
    uiRefreshSteps()
    uiRefreshStatus()
end))

trackConn(ClearBtn.MouseButton1Click:Connect(function()
    if Hub.Playing then
        stopPlayback("Cleared macro")
    end
    table.clear(Hub.MacroSteps)
    Hub.NextUnitId = 1
    addLog("Cleared current macro steps.")
    uiRefreshSteps()
    uiRefreshStatus()
end))

-- Timing & Placement Rules Card
local MacroOptsCard = createCard(MacroPage, "Playback Timing & Placement")

addCycleRow(MacroOptsCard, "Timing Mode", TIMING_MODES, function(v)
    return v
end, function(v)
    return v == Config.TimingMode
end, function(v)
    Config.TimingMode = v
    saveInGameConfig()
    addLog("Timing Mode -> " .. v)
end)

addCheckRow(MacroOptsCard, "Auto-Play Macro on Match Start", Config.AutoPlayMacro, function(state)
    Config.AutoPlayMacro = state
    saveInGameConfig()
    if state then
        Hub.AutoPlayAttemptedRound = false
        if isMatchActive() and #Hub.MacroSteps > 0 and not Hub.Playing and not Hub.Recording then
            Hub.AutoPlayAttemptedRound = true
            addLog("Auto-Play enabled mid-match — starting macro.")
            startPlayback()
        end
    end
end, C.Green)

addCheckRow(MacroOptsCard, "Auto-Walk Loop (Pathfind)", Config.AutoWalkOnStart, function(state)
    Config.AutoWalkOnStart = state
    saveInGameConfig()
    addLog("Auto-Walk Loop -> " .. (state and "ENABLED" or "DISABLED"))
    if state and isMatchActive() and not Hub.MatchEnded and not Hub.Recording then
        startAutoWalkLoop()
    end
end, C.Green)

addCycleRow(MacroOptsCard, "Unit Resolution", UNIT_MATCH_MODES, function(v)
    return v
end, function(v)
    return v == Config.UnitMatchMode
end, function(v)
    Config.UnitMatchMode = v
    saveInGameConfig()
end)

addCheckRow(MacroOptsCard, "Skip Steps If Unit Not Equipped", Config.SkipMissingUnits, function(state)
    Config.SkipMissingUnits = state
    saveInGameConfig()
end, C.Accent)

addCheckRow(MacroOptsCard, "Use Nearby / Fallback Placement", Config.AllowPlacementFallbacks, function(state)
    Config.AllowPlacementFallbacks = state
    saveInGameConfig()
    addLog("Placement Fallbacks -> " .. (state and "ENABLED" or "DISABLED (Exact Spot Only)"))
end, C.Amber)

-- Quick Unit Actions Row
local UnitActionsCard = createCard(MacroPage, "Quick Unit Actions")
local QuickUnitRow = Instance.new("Frame")
QuickUnitRow.Size = UDim2.new(1, 0, 0, 28)
QuickUnitRow.BackgroundTransparency = 1
QuickUnitRow.Parent = UnitActionsCard

local QuickUnitLayout = Instance.new("UIListLayout")
QuickUnitLayout.FillDirection = Enum.FillDirection.Horizontal
QuickUnitLayout.Padding = UDim.new(0, 6)
QuickUnitLayout.Parent = QuickUnitRow

local UpgradeAllBtn = Instance.new("TextButton")
UpgradeAllBtn.Size = UDim2.new(0.5, -3, 1, 0)
UpgradeAllBtn.BackgroundColor3 = C.Row
UpgradeAllBtn.Font = Enum.Font.GothamBold
UpgradeAllBtn.TextSize = 11
UpgradeAllBtn.TextColor3 = C.Text
UpgradeAllBtn.Text = "Upgrade All Units"
UpgradeAllBtn.Parent = QuickUnitRow
addCorner(UpgradeAllBtn, 5)
addStroke(UpgradeAllBtn, C.Stroke, 1)

local SellAllBtn = Instance.new("TextButton")
SellAllBtn.Size = UDim2.new(0.5, -3, 1, 0)
SellAllBtn.BackgroundColor3 = C.Row
SellAllBtn.Font = Enum.Font.GothamBold
SellAllBtn.TextSize = 11
SellAllBtn.TextColor3 = Color3.fromRGB(252, 165, 165)
SellAllBtn.Text = "Sell All My Units"
SellAllBtn.Parent = QuickUnitRow
addCorner(SellAllBtn, 5)
addStroke(SellAllBtn, Color3.fromRGB(127, 45, 50), 1)

trackConn(UpgradeAllBtn.MouseButton1Click:Connect(function()
    if UnitManagerRemote then
        pcall(UnitManagerRemote.FireServer, UnitManagerRemote, nil, "UpgradeAll")
        addLog("Sent UpgradeAll request.")
    elseif UpgradeRemote then
        local tFolder = workspace:FindFirstChild("Towers")
        if tFolder then
            for _, ch in ipairs(tFolder:GetChildren()) do
                if ch:GetAttribute("Owner") == LocalPlayer.UserId then
                    pcall(UpgradeRemote.FireServer, UpgradeRemote, ch)
                end
            end
            addLog("Sent Upgrade to all owned towers.")
        end
    end
end))

trackConn(SellAllBtn.MouseButton1Click:Connect(function()
    local tFolder = workspace:FindFirstChild("Towers")
    if not tFolder then
        return
    end
    local count = 0
    for _, ch in ipairs(tFolder:GetChildren()) do
        if ch:GetAttribute("Owner") == LocalPlayer.UserId then
            if SellRemote then
                pcall(SellRemote.FireServer, SellRemote, ch)
                count = count + 1
            elseif UnitManagerRemote then
                pcall(UnitManagerRemote.FireServer, UnitManagerRemote, ch, "Sell")
                count = count + 1
            end
        end
    end
    addLog("Sold " .. tostring(count) .. " owned units.")
end))

-- Recorded Steps Viewer
local StepsCard = createCard(MacroPage, "Macro Steps (Top 60 Shown)")
local StepsList = Instance.new("ScrollingFrame")
StepsList.Size = UDim2.new(1, 0, 0, 155)
StepsList.BackgroundColor3 = C.Bg
StepsList.BorderSizePixel = 0
StepsList.ScrollBarThickness = 4
StepsList.ScrollBarImageColor3 = C.Stroke
StepsList.CanvasSize = UDim2.fromOffset(0, 0)
StepsList.AutomaticCanvasSize = Enum.AutomaticSize.Y
StepsList.Parent = StepsCard
addCorner(StepsList, 6)
addStroke(StepsList, C.Stroke, 1)

local StepsPad = Instance.new("UIPadding")
StepsPad.PaddingTop = UDim.new(0, 4)
StepsPad.PaddingBottom = UDim.new(0, 4)
StepsPad.PaddingLeft = UDim.new(0, 4)
StepsPad.PaddingRight = UDim.new(0, 4)
StepsPad.Parent = StepsList

local StepsLayout = Instance.new("UIListLayout")
StepsLayout.SortOrder = Enum.SortOrder.LayoutOrder
StepsLayout.Padding = UDim.new(0, 3)
StepsLayout.Parent = StepsList

local function formatStepSummary(idx, step)
    local w = "W" .. tostring(step.wave or 1)
    local act = tostring(step.action or "?")
    local u = "#" .. tostring(step.unit or 0)
    if act == "Place" then
        return string.format("%d. [%s] Place %s %s ($%s)", idx, w, u, tostring(step.tower), formatCash(step.cost or 0))
    elseif act == "Upgrade" then
        return string.format("%d. [%s] Upgrade %s -> Lv%d ($%s)", idx, w, u, (tonumber(step.level) or 0) + 1, formatCash(step.cost or 0))
    elseif act == "Target" then
        return string.format("%d. [%s] Target %s -> %s", idx, w, u, tostring(step.priority))
    elseif act == "Sell" then
        return string.format("%d. [%s @ %.1fs] Sell %s", idx, w, tonumber(step.time) or 0, u)
    end
    return string.format("%d. [%s] %s %s", idx, w, act, u)
end

uiRefreshSteps = function()
    if not isAlive() then
        return
    end
    for _, child in ipairs(StepsList:GetChildren()) do
        if child:IsA("GuiObject") then
            child:Destroy()
        end
    end

    if #Hub.MacroSteps == 0 then
        local empty = Instance.new("TextLabel")
        empty.Size = UDim2.new(1, 0, 0, 28)
        empty.BackgroundTransparency = 1
        empty.Font = Enum.Font.GothamMedium
        empty.TextSize = 11
        empty.TextColor3 = C.Muted
        empty.Text = "No steps yet. Press Record and place/upgrade towers, or load a macro."
        empty.TextWrapped = true
        empty.Parent = StepsList
        return
    end

    local maxShow = math.min(#Hub.MacroSteps, 60)
    for i = 1, maxShow do
        local step = Hub.MacroSteps[i]
        local isCurrent = (Hub.Playing and Hub.CurrentStepIndex == i)

        local row = Instance.new("Frame")
        row.LayoutOrder = i
        row.Size = UDim2.new(1, -6, 0, 22)
        row.BackgroundColor3 = isCurrent and Color3.fromRGB(30, 58, 108) or C.Row
        row.BorderSizePixel = 0
        row.Parent = StepsList
        addCorner(row, 4)

        local lbl = Instance.new("TextLabel")
        lbl.Size = UDim2.new(1, -28, 1, 0)
        lbl.Position = UDim2.fromOffset(6, 0)
        lbl.BackgroundTransparency = 1
        lbl.Font = Enum.Font.GothamMedium
        lbl.TextSize = 11
        lbl.TextColor3 = isCurrent and Color3.new(1, 1, 1) or C.Text
        lbl.TextXAlignment = Enum.TextXAlignment.Left
        lbl.TextTruncate = Enum.TextTruncate.AtEnd
        lbl.Text = formatStepSummary(i, step)
        lbl.Parent = row

        local delBtn = Instance.new("TextButton")
        delBtn.Size = UDim2.fromOffset(18, 18)
        delBtn.Position = UDim2.new(1, -21, 0.5, -9)
        delBtn.BackgroundColor3 = C.Top
        delBtn.Font = Enum.Font.GothamBold
        delBtn.TextSize = 10
        delBtn.TextColor3 = C.Sub
        delBtn.Text = "×"
        delBtn.Parent = row
        addCorner(delBtn, 3)

        trackConn(delBtn.MouseButton1Click:Connect(function()
            if Hub.Playing then
                addLog("Stop playback before removing steps.")
                return
            end
            table.remove(Hub.MacroSteps, i)
            uiRefreshSteps()
            uiRefreshStatus()
        end))
    end
end
end

-- ==================== TAB 2: MATCH ====================
local function buildMatchTab(MatchPage)
local MAP_OPTIONS = {
    { Label = "Game 1 (1)", Key = "1" },
    { Label = "Game 2 (2)", Key = "2" },
    { Label = "Game 3 (3)", Key = "3" },
    { Label = "Game 4 (4)", Key = "4" },
    { Label = "Game 5 (5)", Key = "5" },
    { Label = "Endless (99)", Key = "99" },
    { Label = "Summer (199)", Key = "199" },
    { Label = "Military (299)", Key = "299" },
    { Label = "Christmas Game 1 (49)", Key = "49" },
    { Label = "Christmas Game 2 (49_2)", Key = "49_2" },
}
local DIFF_OPTIONS = {
    { Label = "Easy (1)", Id = 1 },
    { Label = "Medium (2)", Id = 2 },
    { Label = "Hard (3)", Id = 3 },
    { Label = "Impossible (4)", Id = 4 },
    { Label = "Nightmare / Chaos (5)", Id = 5 },
}
local MOD_MODE_OPTIONS = { "Off", "Pick Preferred", "Pick First" }
local function getLiveModifierOptions()
    local items = { { Key = "First Available", Label = "First Available" } }
    local seen = { ["First Available"] = true }
    local function pushKey(key)
        if type(key) ~= "string" or key == "" or seen[key] then
            return
        end
        seen[key] = true
        local info = ModifiersModule and type(ModifiersModule.List) == "table" and ModifiersModule.List[key]
        local label = (type(info) == "table" and type(info.Name) == "string" and info.Name ~= "") and info.Name or key
        table.insert(items, { Key = key, Label = label })
    end

    if ModifiersModule then
        local vf = getValuesFolder()
        local isEndless = vf and vf:FindFirstChild("Endless") and vf.Endless.Value == true
        local isChristmas = vf and vf:FindFirstChild("Christmas") and vf.Christmas.Value == true
        local activeSet = nil

        if isEndless and isChristmas and type(ModifiersModule.Sets) == "table" and type(ModifiersModule.Sets.ChristmasEndless) == "table" then
            activeSet = ModifiersModule.Sets.ChristmasEndless
        elseif type(ModifiersModule.GetSet) == "function" then
            local ok, setTbl = pcall(ModifiersModule.GetSet)
            if ok and type(setTbl) == "table" and #setTbl > 0 then
                activeSet = setTbl
            end
        end

        if type(activeSet) == "table" and #activeSet > 0 then
            for _, k in ipairs(activeSet) do
                pushKey(k)
            end
        elseif type(ModifiersModule.All) == "table" and #ModifiersModule.All > 0 then
            for _, k in ipairs(ModifiersModule.All) do
                pushKey(k)
            end
        elseif type(ModifiersModule.List) == "table" then
            local sorted = {}
            for k in pairs(ModifiersModule.List) do
                table.insert(sorted, k)
            end
            table.sort(sorted)
            for _, k in ipairs(sorted) do
                pushKey(k)
            end
        end
    end

    if #items == 1 then
        for _, k in ipairs({ "Vengeful", "Reanimation", "PiratesCove", "PartyCrashers", "BiteOf87", "Phantoms", "HellMode", "Good", "Naughty" }) do
            pushKey(k)
        end
    end
    return items
end
local END_ACTIONS = { "Play Again", "Return to Lobby", "Off" }

local VoteCard = createCard(MatchPage, "Map / Mode / Difficulty Vote")

addCheckRow(VoteCard, "Auto-Vote on Map Selection", Config.AutoVote, function(state)
    Config.AutoVote = state
    saveInGameConfig()
    if state then
        Hub.VotedRound = false
        Hub.LastVoteSignature = nil
        if isVotingScreenOpen() then
            spawnTracked(function()
                castVoteNow(false)
            end)
        end
    end
end, C.Green)

addCycleRow(VoteCard, "Map / Event", MAP_OPTIONS, function(item)
    return item.Label
end, function(item)
    return item.Key == Config.MapKey
end, function(item)
    Config.MapKey = item.Key
    saveInGameConfig()
    if Config.AutoVote and isVotingScreenOpen() then
        Hub.VotedRound = false
        Hub.LastVoteSignature = nil
        spawnTracked(function()
            castVoteNow(false)
        end)
    end
end)

addStepperRow(VoteCard, "Night / Endless Act", 1, 7, 1, Config.NightNum, function(v)
    return "Night " .. tostring(math.floor(v))
end, function(v)
    Config.NightNum = math.floor(v)
    saveInGameConfig()
    if Config.AutoVote and isVotingScreenOpen() then
        Hub.VotedRound = false
        Hub.LastVoteSignature = nil
        spawnTracked(function()
            castVoteNow(false)
        end)
    end
end)

addCycleRow(VoteCard, "Difficulty Mode", DIFF_OPTIONS, function(item)
    return item.Label
end, function(item)
    return item.Id == Config.DiffIdx
end, function(item)
    Config.DiffIdx = item.Id
    saveInGameConfig()
    if Config.AutoVote and isVotingScreenOpen() then
        Hub.VotedRound = false
        Hub.LastVoteSignature = nil
        spawnTracked(function()
            castVoteNow(false)
        end)
    end
end)

local VoteNowBtn = Instance.new("TextButton")
VoteNowBtn.Size = UDim2.new(1, 0, 0, 28)
VoteNowBtn.BackgroundColor3 = Color3.fromRGB(30, 58, 108)
VoteNowBtn.Font = Enum.Font.GothamBold
VoteNowBtn.TextSize = 12
VoteNowBtn.TextColor3 = Color3.new(1, 1, 1)
VoteNowBtn.Text = "Cast Vote Now"
VoteNowBtn.Parent = VoteCard
addCorner(VoteNowBtn, 6)
addStroke(VoteNowBtn, C.Accent, 1)

trackConn(VoteNowBtn.MouseButton1Click:Connect(function()
    local ok, err = castVoteNow(false)
    if not ok then
        addLog("Vote failed: " .. tostring(err))
    end
end))

local ModCard = createCard(MatchPage, "Modifiers")

local modItems = getLiveModifierOptions()
local modIdx = 1
for i, item in ipairs(modItems) do
    if item.Key == Config.PreferredModifier or item.Label == Config.PreferredModifier then
        modIdx = i
        break
    end
end

local modPrefRow = Instance.new("Frame")
modPrefRow.Size = UDim2.new(1, 0, 0, 30)
modPrefRow.BackgroundColor3 = C.Row
modPrefRow.BorderSizePixel = 0
modPrefRow.Parent = ModCard
addCorner(modPrefRow, 6)
addStroke(modPrefRow, C.Stroke, 1)

local modPrefLbl = Instance.new("TextLabel")
modPrefLbl.Size = UDim2.new(0.45, 0, 1, 0)
modPrefLbl.Position = UDim2.fromOffset(10, 0)
modPrefLbl.BackgroundTransparency = 1
modPrefLbl.Font = Enum.Font.GothamMedium
modPrefLbl.TextSize = 12
modPrefLbl.TextColor3 = C.Text
modPrefLbl.TextXAlignment = Enum.TextXAlignment.Left
modPrefLbl.Text = "Preferred Modifier"
modPrefLbl.Parent = modPrefRow

local modPrefBtn = Instance.new("TextButton")
modPrefBtn.Size = UDim2.new(0.52, -8, 0, 22)
modPrefBtn.Position = UDim2.new(0.48, 0, 0.5, -11)
modPrefBtn.BackgroundColor3 = C.Top
modPrefBtn.Font = Enum.Font.GothamBold
modPrefBtn.TextSize = 11
modPrefBtn.TextColor3 = C.Accent
modPrefBtn.TextTruncate = Enum.TextTruncate.AtEnd
modPrefBtn.Text = modItems[modIdx].Label
modPrefBtn.Parent = modPrefRow
addCorner(modPrefBtn, 5)
addStroke(modPrefBtn, C.Stroke, 1)

local function syncLiveModifierList()
    modItems = getLiveModifierOptions()
    local found = false
    for i, item in ipairs(modItems) do
        if item.Key == Config.PreferredModifier or item.Label == Config.PreferredModifier then
            modIdx = i
            found = true
            break
        end
    end
    if not found then
        modIdx = 1
        if Config.PreferredModifier ~= "First Available" then
            Config.PreferredModifier = "First Available"
            saveInGameConfig()
        end
    end
    modPrefBtn.Text = modItems[modIdx].Label
end

addCycleRow(ModCard, "Auto Modifier", MOD_MODE_OPTIONS, function(v)
    return v
end, function(v)
    return v == Config.AutoModifier
end, function(v)
    Config.AutoModifier = v
    saveInGameConfig()
    syncLiveModifierList()
    if v ~= "Off" then
        Hub.ModifierVotedPrompt = false
        spawnTracked(function()
            tryVoteOpenModifierPrompt(true)
        end)
    end
end)

modPrefRow.LayoutOrder = 99

trackConn(modPrefBtn.MouseButton1Click:Connect(function()
    modItems = getLiveModifierOptions()
    modIdx = (modIdx % #modItems) + 1
    local chosen = modItems[modIdx]
    modPrefBtn.Text = chosen.Label
    Config.PreferredModifier = chosen.Key
    saveInGameConfig()
    if Config.AutoModifier == "Pick Preferred" then
        Hub.ModifierVotedPrompt = false
        spawnTracked(function()
            tryVoteOpenModifierPrompt(true)
        end)
    end
end))

do
    local vf = getValuesFolder()
    if vf then
        for _, vName in ipairs({ "Christmas", "Military", "Endless", "Summer" }) do
            local vObj = vf:FindFirstChild(vName)
            if vObj then
                trackConn(vObj.Changed:Connect(syncLiveModifierList))
            end
        end
    end
end

local SpeedSkipCard = createCard(MatchPage, "Speed & Wave Skip")

addCycleRow(SpeedSkipCard, "Target Game Speed", SPEED_OPTIONS, function(v)
    return v
end, function(v)
    return v == Config.TargetSpeed
end, function(v)
    Config.TargetSpeed = v
    Hub.SpeedCheckedRound = false
    saveInGameConfig()
end)

addCheckRow(SpeedSkipCard, "Auto Skip Waves", Config.AutoSkip, function(state)
    Config.AutoSkip = state
    saveInGameConfig()
    if state then
        spawnTracked(function()
            tryAutoSkipOpenPrompt(true)
        end)
    end
end, C.Green)

addTextInputRow(SpeedSkipCard, "Hold / No-Skip Waves", "e.g. 14, 15", Config.HoldWavesText, function(txt)
    Config.HoldWavesText = tostring(txt or "")
    saveInGameConfig()
    addLog("Hold waves updated: " .. (Config.HoldWavesText ~= "" and Config.HoldWavesText or "None"))
end)

local EndCard = createCard(MatchPage, "Match End (Replay / Lobby)")

addCycleRow(EndCard, "After Match Action", END_ACTIONS, function(v)
    return v
end, function(v)
    return v == Config.AfterMatch
end, function(v)
    Config.AfterMatch = v
    saveInGameConfig()
    Hub.MatchEndActed = false
    if v ~= "Off" then
        local pg = LocalPlayer:FindFirstChildOfClass("PlayerGui")
        local completedGui = pg and pg:FindFirstChild("Completed")
        local paFrame = completedGui and completedGui:FindFirstChild("PlayAgain")
        local endOpen = (paFrame and paFrame:IsA("GuiObject") and paFrame.Visible == true)
        if Hub.MatchEnded or endOpen then
            triggerMatchEndAction(true)
        end
    end
end)

addStepperRow(EndCard, "Match End Delay", 0.5, 10.0, 0.5, Config.EndDelaySec, function(v)
    return string.format("%.1fs", v)
end, function(v)
    Config.EndDelaySec = v
    saveInGameConfig()
end)
end

-- ==================== TAB 3: CONFIGS ====================
local function buildConfigsTab(ConfigsPage)
local FilesCard = createCard(ConfigsPage, "Saved Macro Files")

local MacroNameBox = addTextInputRow(FilesCard, "Macro Name", "e.g. game1_n1", Hub.LoadedMacroName, function(txt)
    Hub.LoadedMacroName = sanitizeMacroName(txt)
end)
UI.MacroNameBox = MacroNameBox

local FileBtnRow = Instance.new("Frame")
FileBtnRow.Size = UDim2.new(1, 0, 0, 28)
FileBtnRow.BackgroundTransparency = 1
FileBtnRow.Parent = FilesCard

local FileBtnLayout = Instance.new("UIListLayout")
FileBtnLayout.FillDirection = Enum.FillDirection.Horizontal
FileBtnLayout.Padding = UDim.new(0, 6)
FileBtnLayout.Parent = FileBtnRow

for _, spec in ipairs({
    { Label = "Save Current", Col = Color3.fromRGB(22, 101, 52), Fn = function() saveMacroToDisk(MacroNameBox.Text) end },
    { Label = "Load Named", Col = C.Row, Fn = function() loadMacroFromDisk(MacroNameBox.Text, false) end },
    { Label = "Refresh List", Col = C.Row, Fn = function() uiRefreshMacroList() end },
}) do
    local b = Instance.new("TextButton")
    b.Size = UDim2.new(0.333, -4, 1, 0)
    b.BackgroundColor3 = spec.Col
    b.Font = Enum.Font.GothamBold
    b.TextSize = 11
    b.TextColor3 = C.Text
    b.Text = spec.Label
    b.Parent = FileBtnRow
    addCorner(b, 5)
    addStroke(b, C.Stroke, 1)
    trackConn(b.MouseButton1Click:Connect(spec.Fn))
end

addCheckRow(FilesCard, "Auto-Load Macro Matching Selected Map/Night", Config.AutoLoadByMap, function(state)
    Config.AutoLoadByMap = state
    saveInGameConfig()
end, C.Accent)

local FilesList = Instance.new("ScrollingFrame")
FilesList.Size = UDim2.new(1, 0, 0, 110)
FilesList.BackgroundColor3 = C.Bg
FilesList.BorderSizePixel = 0
FilesList.ScrollBarThickness = 4
FilesList.ScrollBarImageColor3 = C.Stroke
FilesList.CanvasSize = UDim2.fromOffset(0, 0)
FilesList.AutomaticCanvasSize = Enum.AutomaticSize.Y
FilesList.Parent = FilesCard
addCorner(FilesList, 6)
addStroke(FilesList, C.Stroke, 1)

local FilesPad = Instance.new("UIPadding")
FilesPad.PaddingTop = UDim.new(0, 4)
FilesPad.PaddingBottom = UDim.new(0, 4)
FilesPad.PaddingLeft = UDim.new(0, 4)
FilesPad.PaddingRight = UDim.new(0, 4)
FilesPad.Parent = FilesList

local FilesListLayout = Instance.new("UIListLayout")
FilesListLayout.SortOrder = Enum.SortOrder.LayoutOrder
FilesListLayout.Padding = UDim.new(0, 3)
FilesListLayout.Parent = FilesList

uiRefreshMacroList = function()
    if not isAlive() then
        return
    end
    for _, ch in ipairs(FilesList:GetChildren()) do
        if ch:IsA("GuiObject") then
            ch:Destroy()
        end
    end
    local names = listMacroFiles()
    if #names == 0 then
        local empty = Instance.new("TextLabel")
        empty.Size = UDim2.new(1, 0, 0, 24)
        empty.BackgroundTransparency = 1
        empty.Font = Enum.Font.GothamMedium
        empty.TextSize = 11
        empty.TextColor3 = C.Muted
        empty.Text = "No saved macro files in FNTD_Hub/Macros/"
        empty.Parent = FilesList
        return
    end

    for i, mName in ipairs(names) do
        local row = Instance.new("Frame")
        row.LayoutOrder = i
        row.Size = UDim2.new(1, -6, 0, 24)
        row.BackgroundColor3 = (mName == Hub.LoadedMacroName) and Color3.fromRGB(30, 58, 108) or C.Row
        row.BorderSizePixel = 0
        row.Parent = FilesList
        addCorner(row, 4)

        local nameLbl = Instance.new("TextLabel")
        nameLbl.Size = UDim2.new(1, -98, 1, 0)
        nameLbl.Position = UDim2.fromOffset(8, 0)
        nameLbl.BackgroundTransparency = 1
        nameLbl.Font = Enum.Font.GothamMedium
        nameLbl.TextSize = 11
        nameLbl.TextColor3 = C.Text
        nameLbl.TextXAlignment = Enum.TextXAlignment.Left
        nameLbl.TextTruncate = Enum.TextTruncate.AtEnd
        nameLbl.Text = mName
        nameLbl.Parent = row

        local loadBtn = Instance.new("TextButton")
        loadBtn.Size = UDim2.fromOffset(44, 18)
        loadBtn.Position = UDim2.new(1, -92, 0.5, -9)
        loadBtn.BackgroundColor3 = C.Top
        loadBtn.Font = Enum.Font.GothamBold
        loadBtn.TextSize = 10
        loadBtn.TextColor3 = C.Green
        loadBtn.Text = "Load"
        loadBtn.Parent = row
        addCorner(loadBtn, 4)

        local delBtn = Instance.new("TextButton")
        delBtn.Size = UDim2.fromOffset(40, 18)
        delBtn.Position = UDim2.new(1, -44, 0.5, -9)
        delBtn.BackgroundColor3 = Color3.fromRGB(68, 28, 32)
        delBtn.Font = Enum.Font.GothamBold
        delBtn.TextSize = 10
        delBtn.TextColor3 = Color3.fromRGB(252, 165, 165)
        delBtn.Text = "Del"
        delBtn.Parent = row
        addCorner(delBtn, 4)

        trackConn(loadBtn.MouseButton1Click:Connect(function()
            MacroNameBox.Text = mName
            loadMacroFromDisk(mName, false)
            uiRefreshMacroList()
        end))

        trackConn(delBtn.MouseButton1Click:Connect(function()
            deleteMacroFromDisk(mName)
        end))
    end
end

local SysCard = createCard(ConfigsPage, "ServerHop & System")

addCheckRow(SysCard, "Auto-Execute on ServerHop", initialLoaderCfg.autoExecute, function(state)
    local cfg = readLoaderSettings()
    cfg.autoExecute = state
    saveLoaderSettings(cfg)
    if state then
        armTeleportReloadIfEnabled()
        addLog("Auto-Execute on ServerHop: ENABLED")
    else
        addLog("Auto-Execute on ServerHop: DISABLED (shared with Lobby)")
    end
end, C.Accent)

addSliderRow(SysCard, "Startup Load Delay (Loader / Hub)", 6, 60, initialLoaderCfg.loadDelaySec, function(v)
    return tostring(math.floor(v)) .. "s"
end, function(v)
    local cfg = readLoaderSettings()
    cfg.loadDelaySec = v
    saveLoaderSettings(cfg)
    addLog("Startup load delay -> " .. tostring(v) .. "s (shared)")
end)

addCheckRow(SysCard, "Anti-AFK (No Idle Kick)", Config.AntiAFK, function(state)
    Config.AntiAFK = state
    saveInGameConfig()
end, C.Green)

local LogCard = createCard(ConfigsPage, "Detailed Activity Log (Copyable)")
local LogScroll = Instance.new("ScrollingFrame")
LogScroll.Size = UDim2.new(1, 0, 0, 150)
LogScroll.BackgroundColor3 = C.Bg
LogScroll.BorderSizePixel = 0
LogScroll.ScrollBarThickness = 4
LogScroll.ScrollBarImageColor3 = C.Stroke
LogScroll.CanvasSize = UDim2.fromOffset(0, 0)
LogScroll.AutomaticCanvasSize = Enum.AutomaticSize.Y
LogScroll.Parent = LogCard
addCorner(LogScroll, 5)
addStroke(LogScroll, C.Stroke, 1)

local LogBox = Instance.new("TextLabel")
LogBox.Size = UDim2.new(1, -12, 0, 0)
LogBox.Position = UDim2.fromOffset(6, 6)
LogBox.AutomaticSize = Enum.AutomaticSize.Y
LogBox.BackgroundTransparency = 1
LogBox.Font = Enum.Font.Code
LogBox.TextSize = 11
LogBox.TextColor3 = C.Sub
LogBox.TextXAlignment = Enum.TextXAlignment.Left
LogBox.TextYAlignment = Enum.TextYAlignment.Top
LogBox.TextWrapped = true
LogBox.Text = ""
LogBox.Parent = LogScroll

local LogBtnRow = Instance.new("Frame")
LogBtnRow.Size = UDim2.new(1, 0, 0, 26)
LogBtnRow.BackgroundTransparency = 1
LogBtnRow.Parent = LogCard

local CopyLogBtn = Instance.new("TextButton")
CopyLogBtn.Size = UDim2.new(0.5, -3, 1, 0)
CopyLogBtn.BackgroundColor3 = Color3.fromRGB(30, 58, 108)
CopyLogBtn.Font = Enum.Font.GothamBold
CopyLogBtn.TextSize = 11
CopyLogBtn.TextColor3 = Color3.new(1, 1, 1)
CopyLogBtn.Text = "Copy All Logs"
CopyLogBtn.Parent = LogBtnRow
addCorner(CopyLogBtn, 5)
addStroke(CopyLogBtn, C.Accent, 1)

local ClearLogBtn = Instance.new("TextButton")
ClearLogBtn.Size = UDim2.new(0.5, -3, 1, 0)
ClearLogBtn.Position = UDim2.new(0.5, 3, 0, 0)
ClearLogBtn.BackgroundColor3 = C.Row
ClearLogBtn.Font = Enum.Font.GothamBold
ClearLogBtn.TextSize = 11
ClearLogBtn.TextColor3 = C.Sub
ClearLogBtn.Text = "Clear Log"
ClearLogBtn.Parent = LogBtnRow
addCorner(ClearLogBtn, 5)
addStroke(ClearLogBtn, C.Stroke, 1)

trackConn(CopyLogBtn.MouseButton1Click:Connect(function()
    local fullText = table.concat(Hub.Logs, "\n")
    if fullText == "" then
        UI.FooterLabel.Text = "Log is empty."
        return
    end
    if copyTextToClipboard(fullText) then
        UI.FooterLabel.Text = "Copied " .. tostring(#Hub.Logs) .. " log lines to clipboard!"
    else
        UI.FooterLabel.Text = "Clipboard unavailable in this executor."
    end
end))

trackConn(ClearLogBtn.MouseButton1Click:Connect(function()
    table.clear(Hub.Logs)
    uiRefreshLogs()
end))

uiRefreshLogs = function()
    if not isAlive() then
        return
    end
    LogBox.Text = table.concat(Hub.Logs, "\n")
    if #Hub.Logs > 0 then
        UI.FooterLabel.Text = Hub.Logs[#Hub.Logs]
    end
end
end

buildWindow()
buildMacroTab(UI.Pages.Macro)
buildMatchTab(UI.Pages.Match)
buildConfigsTab(UI.Pages.Configs)

uiRefreshStatus = function()
    if not isAlive() then
        return
    end
    local curW = getCurrentWave()
    local maxW = getTotalWavesText()
    local spd = getSpeedLabel()
    local cash = formatCash(getPlayerMoney())

    UI.LivePillLabel.Text = string.format("W %d/%s • %s • $%s", curW, maxW, spd, cash)

    local stateTxt = "Idle"
    if Hub.Playing then
        stateTxt = string.format("Playing %d/%d", Hub.CurrentStepIndex, #Hub.MacroSteps)
    elseif Hub.Recording then
        stateTxt = "Recording..."
    end

    UI.MacroInfoLabel.Text = string.format("Macro: %s (%d steps) • %s", Hub.LoadedMacroName, #Hub.MacroSteps, stateTxt)
    UI.MiniPill.Text = string.format("FNTD W%d/%s • $%s • %s", curW, maxW, cash, stateTxt)

    if Hub.Playing then
        UI.PlayBtn.BackgroundColor3 = Color3.fromRGB(127, 29, 29)
        UI.PlayBtn.Text = "Stop Macro"
    else
        UI.PlayBtn.BackgroundColor3 = Color3.fromRGB(22, 101, 52)
        UI.PlayBtn.Text = "Play Macro"
    end

    if Hub.Recording then
        UI.RecBtn.BackgroundColor3 = Color3.fromRGB(146, 64, 14)
        UI.RecStroke.Color = C.Amber
        UI.RecBtn.Text = "Stop Rec"
    else
        UI.RecBtn.BackgroundColor3 = C.Row
        UI.RecStroke.Color = C.Stroke
        UI.RecBtn.Text = "Record"
    end
end
end

initUI()

-- Unload Cleanup
function Hub:Unload(opts)
    if not self.Alive then
        return
    end
    self.Alive = false
    self.Playing = false
    self.Recording = false
    self.PlayToken = self.PlayToken + 1
    local fromReload = (type(opts) == "table" and opts.fromReload == true)

    -- Neutralize __namecall callback cleanly without touching hook chain
    if ENV.__FNTD_ACTIVE_NAMECALL_CB == handleNamecall then
        ENV.__FNTD_ACTIVE_NAMECALL_CB = nil
    end

    for _, list in ipairs({ self.Connections, self.TowerConns }) do
        for _, conn in ipairs(list) do
            pcall(function()
                conn:Disconnect()
            end)
        end
        table.clear(list)
    end

    for _, co in ipairs(self.Threads) do
        pcall(task.cancel, co)
    end
    table.clear(self.Threads)

    for _, target in ipairs(self.DestroyTargets) do
        pcall(function()
            target:Destroy()
        end)
    end
    table.clear(self.DestroyTargets)

    if not fromReload then
        local cfg = readLoaderSettings()
        cfg.userUnloaded = true
        saveLoaderSettings(cfg)
    end

    if ENV.FNTD_InGame == self then
        ENV.FNTD_InGame = nil
    end
end

trackConn(UI.UnloadBtn.MouseButton1Click:Connect(function()
    Hub:Unload({ fromReload = false })
end))

trackConn(LocalPlayer.CharacterAdded:Connect(function()
    if not isAlive() then
        return
    end
    Hub.TookStepRound = false
    Hub.AutoWalkAttemptedRound = false
    Hub.WalkOriginPos = nil
end))

-- Anti-AFK Binding
trackConn(LocalPlayer.Idled:Connect(function()
    if not isAlive() or not Config.AntiAFK then
        return
    end
    pcall(function()
        VirtualUser:CaptureController()
        VirtualUser:ClickButton2(Vector2.new())
    end)
end))

-- Initial Setup (load macro BEFORE orchestrator loop starts so AutoPlay never races with disk load)
connectWorkspaceTowers()
if Config.AutoLoadByMap then
    if not loadMacroFromDisk(getAutoMacroName(), true) then
        loadMacroFromDisk(Config.LastMacroName, true)
    end
else
    loadMacroFromDisk(Config.LastMacroName, true)
end

-- Background Match Orchestrator Loop (HUD + Match Restart + Auto Vote + Modifiers + Speed + Skip + Auto Macro)
spawnTracked(function()
    local wasActiveMatch = false
    local prevWave = 0
    local lastSpeedAttempt = 0
    local lastVoteAttempt = 0
    local speedSeenCycle = {}
    local speedTogglesDone = 0

    while isAlive() do
        local okIter, errIter = pcall(function()
            resolveGameDeps(0)
            connectWorkspaceTowers()
            bindGameRemotes()

            local curWave = getCurrentWave()
            local modeLoaded = isModeLoaded()
            local pg = LocalPlayer:FindFirstChildOfClass("PlayerGui")
            local completedGui = pg and pg:FindFirstChild("Completed")
            local playAgainFrame = completedGui and completedGui:FindFirstChild("PlayAgain")
            local endVisible = (playAgainFrame and playAgainFrame:IsA("GuiObject") and playAgainFrame.Visible == true)

            -- Detect Completed GUI (even if script started or AfterMatch was switched AFTER win/lose)
            if endVisible then
                if not Hub.MatchEnded then
                    Hub.MatchEndedAt = os.clock()
                end
                if Config.AfterMatch ~= "Off" and not Hub.MatchEndHandling then
                    if not Hub.MatchEndActed then
                        triggerMatchEndAction(false)
                    elseif (os.clock() - (Hub.LastMatchEndActionAt or 0)) >= 5.5 then
                        local tpLbl = playAgainFrame:FindFirstChild("Teleporting")
                        local tpTxt = tpLbl and tostring(tpLbl.Text or "") or ""
                        if tpTxt ~= "Playing again..." and tpTxt ~= "Going to lobby..." then
                            Hub.MatchEndActed = false
                            triggerMatchEndAction(true)
                        end
                    end
                else
                    Hub.MatchEnded = true
                end
            end

            -- Detect round reset (returning to Wave 0 voting/waiting OR in-place PlayAgain restarting at Wave 1)
            local inPlaceRestart = (prevWave > 1 and curWave <= 1) or (prevWave == 1 and curWave == 1 and (os.clock() - (Hub.MatchEndedAt or 0)) >= 1.5)
            if Hub.MatchEnded and not endVisible and ((curWave == 0 and not isBossRushActive()) or inPlaceRestart) then
                wasActiveMatch = false
                Hub.MatchEnded = false
                Hub.MatchEndActed = false
                Hub.MatchStartTime = nil
                Hub.VotedRound = false
                Hub.LastVoteSignature = nil
                Hub.SpeedCheckedRound = false
                Hub.AutoPlayAttemptedRound = false
                Hub.ModifierVotedPrompt = false
                Hub.LastSkipHandledVoteId = nil
                Hub.LastSkipAttemptWave = nil
                Hub.TookStepRound = false
                Hub.AutoWalkAttemptedRound = false
                Hub.NeedStepRetry = false
                Hub.WalkOriginPos = nil
                table.clear(speedSeenCycle)
                speedTogglesDone = 0
                addLog("Round reset detected — ready for next match.")
            end

            -- Detect transition into active round (only AFTER voting finishes and Wave >= 1 / BossRush starts)
            local activeMatchNow = isMatchActive()
            if activeMatchNow and not wasActiveMatch then
                wasActiveMatch = true
                Hub.MatchStartTime = os.clock()
                Hub.SpeedCheckedRound = false
                Hub.AutoPlayAttemptedRound = false
                table.clear(speedSeenCycle)
                speedTogglesDone = 0

                if Config.AutoLoadByMap then
                    local autoName = getAutoMacroName()
                    if loadMacroFromDisk(autoName, true) then
                        UI.MacroNameBox.Text = autoName
                    end
                end
            elseif not activeMatchNow and wasActiveMatch then
                if curWave == 0 and not isBossRushActive() and not endVisible then
                    wasActiveMatch = false
                    Hub.MatchEnded = false
                    Hub.MatchEndActed = false
                    Hub.MatchStartTime = nil
                    Hub.VotedRound = false
                    Hub.LastVoteSignature = nil
                    Hub.SpeedCheckedRound = false
                    Hub.AutoPlayAttemptedRound = false
                    Hub.ModifierVotedPrompt = false
                Hub.LastSkipHandledVoteId = nil
                Hub.LastSkipAttemptWave = nil
                Hub.TookStepRound = false
                Hub.AutoWalkAttemptedRound = false
                Hub.NeedStepRetry = false
                Hub.WalkOriginPos = nil
                    table.clear(speedSeenCycle)
                    speedTogglesDone = 0
                    addLog("Round reset detected — ready for next match.")
                end
            end
            prevWave = curWave

            -- Auto-Walk Loop (runs continuously during active match while AutoWalkOnStart is checked)
            if activeMatchNow and Config.AutoWalkOnStart and not Hub.AutoWalkRunning and not Hub.Recording and not Hub.MatchEnded then
                Hub.AutoWalkAttemptedRound = true
                startAutoWalkLoop()
            end

            -- Auto-Play Macro (starts immediately once Hotbar is populated, or after 0.3s settle)
            if activeMatchNow and Config.AutoPlayMacro and not Hub.AutoPlayAttemptedRound and #Hub.MacroSteps > 0 and not Hub.Playing and not Hub.Recording then
                local bySlot = getHotbarMap()
                local settled = (next(bySlot) ~= nil) or ((os.clock() - (Hub.MatchStartTime or 0)) >= 0.3)
                if settled then
                    Hub.AutoPlayAttemptedRound = true
                    addLog("Match active — auto-starting macro.")
                    startPlayback()
                end
            end

            -- Auto Vote during GameSelection (works on initial arrival, already-open voting, or toggle ON)
            if Config.AutoVote and not Hub.VotedRound and isVotingScreenOpen() and VoteRemote then
                local nowClk = os.clock()
                if (nowClk - math.max(lastVoteAttempt, Hub.LastVoteAttemptAt or 0)) >= 1.25 then
                    lastVoteAttempt = nowClk
                    castVoteNow(true)
                end
            end

            -- Auto Modifier & SkipWave catch-up for prompts already visible before Hub loaded or toggled ON
            if Config.AutoModifier ~= "Off" then
                tryVoteOpenModifierPrompt(false)
            end
            if Config.AutoSkip then
                tryAutoSkipOpenPrompt(false)
            end

            -- Auto GameSpeed Toggle (respects VIP/gamepass maximum without infinite toggle loops)
            if activeMatchNow and Config.TargetSpeed ~= "Off" and not Hub.SpeedCheckedRound and GameSpeedRemote then
                local wantedSpeed = SPEED_TO_NUM[Config.TargetSpeed]
                local currentSpeed = getCurrentSpeedNum()
                if wantedSpeed and math.abs(currentSpeed - wantedSpeed) < 0.05 then
                    Hub.SpeedCheckedRound = true
                elseif (os.clock() - lastSpeedAttempt) >= 0.45 then
                    lastSpeedAttempt = os.clock()
                    speedSeenCycle[currentSpeed] = true
                    pcall(GameSpeedRemote.FireServer, GameSpeedRemote)
                    speedTogglesDone = speedTogglesDone + 1

                    if speedTogglesDone >= 5 then
                        local bestAvailable = 1
                        for spdNum in pairs(speedSeenCycle) do
                            if spdNum <= wantedSpeed and spdNum > bestAvailable then
                                bestAvailable = spdNum
                            end
                        end
                        if math.abs(currentSpeed - bestAvailable) < 0.05 then
                            Hub.SpeedCheckedRound = true
                            addLog("Target speed locked to max unlocked (" .. tostring(bestAvailable) .. "x).")
                        elseif speedTogglesDone >= 9 then
                            Hub.SpeedCheckedRound = true
                        end
                    end
                end
            end

            uiRefreshStatus()
        end)

        if not okIter then
            addLog("Loop notice: " .. tostring(errIter))
        end
        task.wait(0.35)
    end
end)

UI.MacroNameBox.Text = Hub.LoadedMacroName
uiRefreshMacroList()
uiRefreshSteps()
uiRefreshStatus()
addLog("In-Game Hub initialized (Map " .. tostring(Config.MapKey) .. ", Night " .. tostring(Config.NightNum) .. ").")

pcall(function()
    StarterGui:SetCore("SendNotification", {
        Title = "FNTD Match Hub",
        Text = "Ready (" .. tostring(#Hub.MacroSteps) .. " macro steps loaded).",
        Duration = 3,
    })
end)
