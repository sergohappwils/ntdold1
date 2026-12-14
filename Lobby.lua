--[[
    FNTD / OFNTD — Lobby Hub (Summon, Mailbox, Portals, Detailed Logs)
    PlaceId: 112786496955285
    Features:
      - Summon Tab: Auto Summon (Normal / Military / Christmas), Auto-Delete rarities, Pity & Balances
      - Mail Tab: Exact FNTD Mailbox sender (Recipient lookup with persistent username, Units / Items / Presents / Currencies,
                  Wins/Cooldown checks, Amount & Message, Claim All Inbox)
      - Portals Tab: Auto-Join Empty Portals (Christmas / Christmas Endless / Event / Normal / Endless, Solo 1P..4P)
                     using direct CFrame teleport + TouchPart + ElevatorStart (no pathfinding)
      - Logs & Sys Tab: Shared Auto-Execute on ServerHop checkmark, Anti-AFK, Full Detailed Logs + Copy Logs
      - Anti-Double-Load Singleton + Clean Unload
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

local HAD_PREV_LOBBY = (ENV.FNTD_Lobby ~= nil)
if ENV.FNTD_Lobby and type(ENV.FNTD_Lobby.Unload) == "function" then
    pcall(ENV.FNTD_Lobby.Unload, ENV.FNTD_Lobby, { fromReload = true })
end

ENV.__FNTD_LOBBY_SEQ = (ENV.__FNTD_LOBBY_SEQ or 0) + 1
local MY_SEQ = ENV.__FNTD_LOBBY_SEQ
ENV.__FNTD_ACTIVE_JOB = SESSION_KEY
ENV.__FNTD_ACTIVE_DM = game
ENV.__FNTD_ACTIVE_AT = os.clock()

local HUB_DIR = "FNTD_Hub"
local LOADER_SETTINGS_FILE = HUB_DIR .. "/loader_settings.json"
local LOADER_SETTINGS_BAK = HUB_DIR .. "/loader_settings.json.bak"
local LOBBY_SETTINGS_FILE = HUB_DIR .. "/lobby_settings.json"
local LOBBY_SETTINGS_BAK = HUB_DIR .. "/lobby_settings.json.bak"
local GUI_NAME = "FNTD_Lobby_Hub"
local DEFAULT_REPO_BASE = "https://raw.githubusercontent.com/sergohappwils/ntdold1/refs/heads/main/"

local Hub = {
    Alive = true,
    Minimized = false,
    ActiveTab = "Summon",
    HatchBusy = false,
    InPortal = false,
    PortalBusy = false,
    MailBusy = false,
    LastMailSentAt = 0,
    LastAutoStartAt = 0,
    ResolvedRecipient = nil, -- { UserId = number, Name = string }
    SelectedMailEntry = nil, -- entry from buildMailEntries
    MailEntries = {},
    InboxItems = {},
    Stats = {
        Hatched = 0,
        Secrets = 0,
        Shinies = 0,
        LastDrop = "None",
        SentGifts = 0,
    },
    BoundRemotes = {},
    Connections = {},
    Threads = {},
    DestroyTargets = {},
    Logs = {},
}
ENV.FNTD_Lobby = Hub

local function isAlive()
    return Hub.Alive and ENV.__FNTD_LOBBY_SEQ == MY_SEQ
end

local function trackConn(conn)
    if conn then
        table.insert(Hub.Connections, conn)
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

-- Shared Loader Settings (synchronized with Loader & InGame)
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
if ENV.__FNTD_LOADER_WAITED_DM ~= game and not HAD_PREV_LOBBY then
    local waitSec = math.clamp(math.floor((tonumber(initialLoaderCfg.loadDelaySec) or 10) + 0.5), 6, 60)
    pcall(function()
        StarterGui:SetCore("SendNotification", {
            Title = "FNTD Lobby Hub",
            Text = "Waiting " .. tostring(waitSec) .. "s for game to finish loading...",
            Duration = 3,
        })
    end)
    task.wait(waitSec)
    ENV.__FNTD_LOADER_WAITED_DM = game
end

-- Persistent Lobby Config
local Config = {
    Banner = "Normal",         -- "Normal" | "Military" | "Christmas"
    BatchMode = "Auto Best",   -- "Auto Best" | "50x" | "10x" | "1x" | "Max"
    AutoSummon = false,
    DelaySec = 0.35,
    StopOnTopTier = false,
    MailRecipient = "",
    MailCategory = "Units",    -- "Units" | "Items & Presents" | "Currencies"
    MailMessage = "",
    PortalGroup = "Christmas", -- "Christmas" | "Christmas Endless" | "Event" | "Normal" | "Endless"
    PortalSize = "Solo (1P)",  -- "Solo (1P)" | "Any Empty" | "Duo (2P)" | "Trio (3P)" | "Squad (4P)"
    AutoStartElevator = true,
    AutoJoinPortal = false,
    AntiAFK = true,
    WindowX = nil,
    WindowY = nil,
}

local PORTAL_GROUPS = { "Christmas", "Christmas Endless", "Event", "Normal", "Endless" }
local PORTAL_SIZES = { "Solo (1P)", "Any Empty", "Duo (2P)", "Trio (3P)", "Squad (4P)" }
local MAIL_CATEGORIES = { "Units", "Items & Presents", "Currencies" }

local function loadLobbyConfig()
    local saved = readJsonWithBackup(LOBBY_SETTINGS_FILE, LOBBY_SETTINGS_BAK)
    if not saved then
        return
    end
    if saved.Banner == "Normal" or saved.Banner == "Military" or saved.Banner == "Christmas" then
        Config.Banner = saved.Banner
    end
    if saved.BatchMode == "Auto Best" or saved.BatchMode == "50x" or saved.BatchMode == "10x" or saved.BatchMode == "1x" or saved.BatchMode == "Max" then
        Config.BatchMode = saved.BatchMode
    end
    Config.AutoSummon = (saved.AutoSummon == true)
    if type(saved.DelaySec) == "number" then
        Config.DelaySec = math.clamp(saved.DelaySec, 0.15, 3.0)
    end
    Config.StopOnTopTier = (saved.StopOnTopTier == true)
    if type(saved.MailRecipient) == "string" then
        Config.MailRecipient = saved.MailRecipient
    end
    if type(saved.MailCategory) == "string" and table.find(MAIL_CATEGORIES, saved.MailCategory) then
        Config.MailCategory = saved.MailCategory
    end
    if type(saved.MailMessage) == "string" then
        Config.MailMessage = saved.MailMessage
    end
    if type(saved.PortalGroup) == "string" and table.find(PORTAL_GROUPS, saved.PortalGroup) then
        Config.PortalGroup = saved.PortalGroup
    end
    if type(saved.PortalSize) == "string" and table.find(PORTAL_SIZES, saved.PortalSize) then
        Config.PortalSize = saved.PortalSize
    end
    if saved.AutoStartElevator ~= nil then
        Config.AutoStartElevator = (saved.AutoStartElevator == true)
    end
    Config.AutoJoinPortal = (saved.AutoJoinPortal == true)
    if saved.AntiAFK ~= nil then
        Config.AntiAFK = (saved.AntiAFK == true)
    end
    if type(saved.WindowX) == "number" and type(saved.WindowY) == "number" then
        Config.WindowX = saved.WindowX
        Config.WindowY = saved.WindowY
    end
end

local function saveLobbyConfig()
    writeJsonWithBackup(LOBBY_SETTINGS_FILE, LOBBY_SETTINGS_BAK, Config)
end

loadLobbyConfig()

-- Game Modules & Remotes (strictly matching decompiled FNTD Lobby)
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

local ClientState, GlobalBoosts, SummonsConfig, TowersConfig, ItemsConfig, PresentsConfig, MailboxConfig
local PlayerDataRemotes, HatchRemote, AutoDeleteRemote
local MailLookupRemote, MailSendRemote, MailGetInboxRemote, MailClaimRemote, MailInboxUpdatedRemote
local ElevatorStartRemote, ElevatorExitRemote, ElevatorCountRemote

local function resolveLobbyDeps(maxWaitSec)
    local deadline = os.clock() + (tonumber(maxWaitSec) or 0)
    while true do
        local ModulesFolder = ReplicatedStorage:FindFirstChild("Modules")
        local ConfigsFolder = ReplicatedStorage:FindFirstChild("Configs")
        local RemotesFolder = ReplicatedStorage:FindFirstChild("Remotes")

        if ModulesFolder then
            ClientState = ClientState or safeRequire(ModulesFolder:FindFirstChild("PlayerData") and ModulesFolder.PlayerData:FindFirstChild("ClientState"))
            GlobalBoosts = GlobalBoosts or safeRequire(ModulesFolder:FindFirstChild("Misc") and ModulesFolder.Misc:FindFirstChild("GlobalBoosts"))
        end
        if ConfigsFolder then
            SummonsConfig = SummonsConfig or safeRequire(ConfigsFolder:FindFirstChild("Summons"))
            TowersConfig = TowersConfig or safeRequire(ConfigsFolder:FindFirstChild("Towers"))
            ItemsConfig = ItemsConfig or safeRequire(ConfigsFolder:FindFirstChild("Items"))
            PresentsConfig = PresentsConfig or safeRequire(ConfigsFolder:FindFirstChild("Presents"))
            MailboxConfig = MailboxConfig or safeRequire(ConfigsFolder:FindFirstChild("Mailbox"))
        end

        if RemotesFolder then
            local SummonsRemotes = RemotesFolder:FindFirstChild("Summons")
            local MiscRemotes = RemotesFolder:FindFirstChild("Misc")
            PlayerDataRemotes = PlayerDataRemotes or RemotesFolder:FindFirstChild("PlayerData")
            local MailboxRemotes = RemotesFolder:FindFirstChild("Mailbox")
            local MainRemotes = RemotesFolder:FindFirstChild("Main")

            if SummonsRemotes then
                HatchRemote = HatchRemote or SummonsRemotes:FindFirstChild("Hatch")
            end
            if MiscRemotes then
                AutoDeleteRemote = AutoDeleteRemote or MiscRemotes:FindFirstChild("AutoDelete")
            end
            if MailboxRemotes then
                MailLookupRemote = MailLookupRemote or MailboxRemotes:FindFirstChild("Lookup")
                MailSendRemote = MailSendRemote or MailboxRemotes:FindFirstChild("Send")
                MailGetInboxRemote = MailGetInboxRemote or MailboxRemotes:FindFirstChild("GetInbox")
                MailClaimRemote = MailClaimRemote or MailboxRemotes:FindFirstChild("Claim")
                MailInboxUpdatedRemote = MailInboxUpdatedRemote or MailboxRemotes:FindFirstChild("InboxUpdated")
            end
            if MainRemotes then
                ElevatorStartRemote = ElevatorStartRemote or MainRemotes:FindFirstChild("ElevatorStart")
                ElevatorExitRemote = ElevatorExitRemote or MainRemotes:FindFirstChild("Exit")
                ElevatorCountRemote = ElevatorCountRemote or MainRemotes:FindFirstChild("ElevatorCount")
            end
        end

        if (ClientState and HatchRemote and ElevatorStartRemote and MailLookupRemote) or os.clock() >= deadline then
            break
        end
        task.wait(0.2)
    end
end

resolveLobbyDeps(8)

local BASE_NORMAL_PRICES = { [1] = 100, [10] = 900, [50] = 4500 }
local MILITARY_PRICES = { [1] = 1, [10] = 10, [50] = 50 }
local BASE_XMAS_PRICES = (SummonsConfig and SummonsConfig.Christmas and SummonsConfig.Christmas.Prices)
    or { [1] = 100, [10] = 900, [50] = 4500 }

local function getPlayerData()
    if ClientState and type(ClientState.GetData) == "function" then
        local ok, data = pcall(ClientState.GetData)
        if ok and type(data) == "table" then
            return data
        end
    end
    return nil
end

local function formatNumber(n)
    local num = math.floor(tonumber(n) or 0)
    if num >= 1e6 then
        return string.format("%.2fM", num / 1e6)
    elseif num >= 1e3 then
        return string.format("%.1fK", num / 1e3)
    end
    return tostring(num)
end

-- Forward UI callbacks
local uiRefreshLogs = function() end
local uiSetFooter = function() end
local uiRefreshMailList = function() end
local uiRefreshMailSelected = function() end
local uiRefreshDisplay = function() end

local function addLog(category, msg)
    local line = string.format("[%s][%s] %s", os.date("%H:%M:%S"), tostring(category), tostring(msg))
    table.insert(Hub.Logs, line)
    while #Hub.Logs > 120 do
        table.remove(Hub.Logs, 1)
    end
    uiRefreshLogs()
    uiSetFooter(line)
end

local function copyTextToClipboard(text)
    local fn = setclipboard or toclipboard or (Clipboard and Clipboard.set)
    if type(fn) == "function" then
        local ok = pcall(fn, text)
        return ok
    end
    return false
end

-- Summon Helpers
local function getBannerPrices(banner)
    if banner == "Military" then
        return MILITARY_PRICES
    elseif banner == "Christmas" then
        if GlobalBoosts and type(GlobalBoosts.ChristmasSummonPrice) == "function" then
            return {
                [1] = GlobalBoosts.ChristmasSummonPrice(BASE_XMAS_PRICES[1] or 100),
                [10] = GlobalBoosts.ChristmasSummonPrice(BASE_XMAS_PRICES[10] or 900),
                [50] = GlobalBoosts.ChristmasSummonPrice(BASE_XMAS_PRICES[50] or 4500),
            }
        end
        return BASE_XMAS_PRICES
    else
        if GlobalBoosts and type(GlobalBoosts.SummonPrice) == "function" then
            return {
                [1] = GlobalBoosts.SummonPrice(BASE_NORMAL_PRICES[1]),
                [10] = GlobalBoosts.SummonPrice(BASE_NORMAL_PRICES[10]),
                [50] = GlobalBoosts.SummonPrice(BASE_NORMAL_PRICES[50]),
            }
        end
        return BASE_NORMAL_PRICES
    end
end

local function getBannerCurrencyInfo(banner, data)
    local d = data or {}
    if banner == "Military" then
        return "Medals", tonumber(d.Medals) or 0
    elseif banner == "Christmas" then
        return "Cookies", tonumber(d.Cookies) or 0
    end
    return "Tokens", tonumber(d.Tokens) or 0
end

local function getPityInfo(banner, data)
    local pityTbl = data and data.Pity
    if type(pityTbl) ~= "table" then
        return 0, 500
    end
    if banner == "Military" then
        return math.floor(tonumber(pityTbl.Military) or 0), 500
    elseif banner == "Christmas" then
        local maxPity = (SummonsConfig and SummonsConfig.Christmas and tonumber(SummonsConfig.Christmas.PityAt)) or 500
        return math.floor(tonumber(pityTbl.Christmas) or 0), maxPity
    end
    return math.floor(tonumber(pityTbl.Normal) or 0), 500
end

local function resolveBatchCount(modeStr, balance, prices)
    if modeStr == "50x" then
        return 50, prices[50]
    elseif modeStr == "10x" then
        return 10, prices[10]
    elseif modeStr == "1x" then
        return 1, prices[1]
    elseif modeStr == "Max" then
        local unitCost = (prices[50] and prices[50] > 0) and (prices[50] / 50) or prices[1]
        return "Max", unitCost
    end
    if balance >= prices[50] then
        return 50, prices[50]
    elseif balance >= prices[10] then
        return 10, prices[10]
    end
    return 1, prices[1]
end

local function detectAutoDeleteRarities()
    local protected = {
        Secret = true,
        Nightmare = true,
        Apex = true,
        Exclusive = true,
    }
    local list = {}
    local seen = {}

    local pg = LocalPlayer:FindFirstChildOfClass("PlayerGui")
    local summonGui = pg and pg:FindFirstChild("Summon")
    local sFrame = summonGui and summonGui:FindFirstChild("SummonFrame")
    local raritiesFolder = sFrame and sFrame:FindFirstChild("Rarities")
    if raritiesFolder then
        for _, child in ipairs(raritiesFolder:GetChildren()) do
            if child:IsA("GuiButton") and not protected[child.Name] and not seen[child.Name] then
                seen[child.Name] = true
                table.insert(list, child.Name)
            end
        end
    end

    for _, r in ipairs({ "Uncommon", "Rare", "Epic", "Mythic" }) do
        if not seen[r] then
            seen[r] = true
            table.insert(list, r)
        end
    end

    local orderRank = { Common = 1, Uncommon = 2, Rare = 3, Epic = 4, Mythic = 5 }
    table.sort(list, function(a, b)
        local ra = orderRank[a] or 99
        local rb = orderRank[b] or 99
        if ra ~= rb then
            return ra < rb
        end
        return a < b
    end)

    return list
end

-- Mailbox Helpers (exact parity with PlayerGui.Mailbox.Client & Configs.Mailbox)
local RARITY_ORDER = {
    "Shiny", "Apex", "Void", "Limited Fuse", "Nightmare", "Secret",
    "Limited", "Mythic", "Epic", "Rare", "Uncommon", "Common",
}

local function getRarityRank(rarityName)
    return table.find(RARITY_ORDER, rarityName or "") or 99
end

local function getMailLimits()
    local cfg = MailboxConfig or {}
    return {
        MinWins = tonumber(cfg.MinWins) or 10,
        SendCooldown = tonumber(cfg.SendCooldown) or 10,
        MaxTowersPerGift = tonumber(cfg.MaxTowersPerGift) or 100,
        MaxItemsPerGift = tonumber(cfg.MaxItemsPerGift) or 10000,
        MaxMessageLength = tonumber(cfg.MaxMessageLength) or 100,
        Currencies = type(cfg.Currencies) == "table" and cfg.Currencies or { Tokens = {}, Medals = {}, Cookies = {} },
        BlockedItems = type(cfg.BlockedItems) == "table" and cfg.BlockedItems or { Souls = false },
    }
end

local function isSameMailEntry(a, b)
    if not a or not b or a.Kind ~= b.Kind then
        return false
    end
    if a.Kind ~= "Tower" then
        return a.Key == b.Key
    end
    if a.Unique or b.Unique then
        return a.Key == b.Key
    end
    return a.Name == b.Name
        and (a.Shiny == true) == (b.Shiny == true)
        and tostring(a.Enchant or "") == tostring(b.Enchant or "")
        and math.floor(tonumber(a.Stars) or 0) == math.floor(tonumber(b.Stars) or 0)
end

local function buildMailEntries(category, searchText)
    local data = getPlayerData()
    local limits = getMailLimits()
    local entries = {}
    if not data then
        return entries
    end

    if category == "Units" then
        local grouped = {}
        local towerDefs = TowersConfig and TowersConfig.Towers or {}
        for keyId, unit in pairs(data.Towers or {}) do
            if type(unit) == "table" and towerDefs[unit.Name] then
                local isUnique = (unit.SignedBy ~= nil or unit.Serial ~= nil)
                local enchantStr = (type(unit.Enchant) == "string" and #unit.Enchant > 1) and unit.Enchant or ""
                local starsInt = math.floor(tonumber(unit.Stars) or 0)
                local groupId = isUnique
                    and tostring(keyId)
                    or table.concat({ tostring(unit.Name), unit.Shiny and "1" or "0", enchantStr, tostring(starsInt) }, "|")

                local entry = grouped[groupId]
                if not entry then
                    local tDef = towerDefs[unit.Name]
                    local rarity = unit.Shiny and "Shiny" or (tDef and tDef.Rarity or "Common")
                    local tagParts = {}
                    if unit.Shiny then
                        table.insert(tagParts, "Shiny")
                    end
                    if enchantStr ~= "" then
                        table.insert(tagParts, enchantStr)
                    end
                    if starsInt > 0 then
                        table.insert(tagParts, string.rep("*", starsInt))
                    end
                    local displayName = unit.Name .. (#tagParts > 0 and (" [" .. table.concat(tagParts, ", ") .. "]") or "")
                    entry = {
                        Kind = "Tower",
                        Key = nil,
                        Name = unit.Name,
                        DisplayName = displayName,
                        Rarity = rarity,
                        Shiny = (unit.Shiny == true),
                        Enchant = enchantStr,
                        Stars = starsInt,
                        Unique = isUnique,
                        Serial = unit.Serial,
                        Max = 0,
                    }
                    grouped[groupId] = entry
                end

                if not (unit.Locked or unit.Equipped) then
                    entry.Max = entry.Max + 1
                    entry.Key = entry.Key or keyId
                end
            end
        end

        for _, entry in pairs(grouped) do
            if entry.Max > 0 and entry.Key ~= nil then
                if entry.Unique then
                    entry.Max = 1
                end
                entry.Max = math.min(entry.Max, limits.MaxTowersPerGift)
                table.insert(entries, entry)
            end
        end
    elseif category == "Items & Presents" then
        local iDefs = ItemsConfig or {}
        for itemKey, rawAmt in pairs(data.Items or {}) do
            local amt = math.floor(tonumber(rawAmt) or 0)
            if iDefs[itemKey] and not limits.BlockedItems[itemKey] and amt >= 1 then
                local def = iDefs[itemKey]
                table.insert(entries, {
                    Kind = "Item",
                    Key = itemKey,
                    Name = itemKey,
                    DisplayName = tostring(def.Name or itemKey) .. " (Item)",
                    Rarity = tostring(def.Rarity or "Common"),
                    Max = math.min(amt, limits.MaxItemsPerGift),
                })
            end
        end

        local pDefs = PresentsConfig and PresentsConfig.Presents or {}
        for presKey, rawAmt in pairs(data.Presents or {}) do
            local amt = math.floor(tonumber(rawAmt) or 0)
            if pDefs[presKey] and amt >= 1 then
                local def = pDefs[presKey]
                table.insert(entries, {
                    Kind = "Present",
                    Key = presKey,
                    Name = presKey,
                    DisplayName = tostring(def.Name or (presKey .. " Present")) .. " (Present)",
                    Rarity = tostring(def.Rarity or "Common"),
                    Max = math.min(amt, limits.MaxItemsPerGift),
                })
            end
        end
    else
        -- Currencies
        for currKey in pairs(limits.Currencies) do
            local bal = math.floor(tonumber(data[currKey]) or 0)
            if bal >= 1 then
                table.insert(entries, {
                    Kind = "Currency",
                    Key = currKey,
                    Name = currKey,
                    DisplayName = currKey,
                    Rarity = "Currency",
                    Max = bal,
                })
            end
        end
    end

    local needle = string.lower(tostring(searchText or ""):gsub("^%s+", ""):gsub("%s+$", ""))
    if needle ~= "" then
        local filtered = {}
        for _, entry in ipairs(entries) do
            if string.find(string.lower(entry.DisplayName), needle, 1, true)
                or string.find(string.lower(entry.Rarity or ""), needle, 1, true)
            then
                table.insert(filtered, entry)
            end
        end
        entries = filtered
    end

    table.sort(entries, function(a, b)
        local ra = getRarityRank(a.Rarity)
        local rb = getRarityRank(b.Rarity)
        if ra ~= rb then
            return ra < rb
        end
        return a.DisplayName < b.DisplayName
    end)

    return entries
end

local function lookupRecipient(usernameRaw)
    local clean = tostring(usernameRaw or ""):gsub("^%s+", ""):gsub("%s+$", "")
    if clean == "" then
        return false, "Enter a recipient username first."
    end
    if not MailLookupRemote then
        return false, "Mailbox.Lookup remote not found."
    end

    addLog("Mail", "Looking up player '" .. clean .. "'...")
    local ok, res = pcall(MailLookupRemote.InvokeServer, MailLookupRemote, clean)
    if ok and type(res) == "table" and res.Ok and res.UserId then
        Hub.ResolvedRecipient = {
            UserId = res.UserId,
            Name = tostring(res.Name or clean),
        }
        Config.MailRecipient = Hub.ResolvedRecipient.Name
        saveLobbyConfig()
        addLog("Mail", string.format("Resolved recipient: %s (UserId: %s)", Hub.ResolvedRecipient.Name, tostring(Hub.ResolvedRecipient.UserId)))
        return true, Hub.ResolvedRecipient
    end

    local errMsg = (ok and type(res) == "table" and res.Error) or "Player not found."
    addLog("Mail", "Lookup failed for '" .. clean .. "': " .. tostring(errMsg))
    return false, tostring(errMsg)
end

local function claimAllInboxGifts()
    if not MailGetInboxRemote or not MailClaimRemote then
        addLog("Mail", "Inbox remotes not available.")
        return false, "Inbox remotes missing"
    end
    local okList, list = pcall(MailGetInboxRemote.InvokeServer, MailGetInboxRemote)
    if not okList or type(list) ~= "table" then
        addLog("Mail", "Failed to read inbox: " .. tostring(list))
        return false, "Failed to read inbox"
    end
    Hub.InboxItems = list
    if #list == 0 then
        addLog("Mail", "Inbox is empty (0 gifts to claim).")
        return true, "Inbox empty (0)"
    end
    local claimed = 0
    for _, gift in ipairs(list) do
        if not isAlive() then
            break
        end
        if type(gift) == "table" and gift.Id ~= nil then
            local okC, resC = pcall(MailClaimRemote.InvokeServer, MailClaimRemote, gift.Id)
            if okC and type(resC) == "table" and resC.Ok then
                claimed = claimed + 1
                addLog("Mail", string.format("Claimed gift #%s (%s x%s)", tostring(gift.Id), tostring(gift.Name or gift.Kind), tostring(gift.Amount or 1)))
            else
                local cErr = (type(resC) == "table" and resC.Error) or tostring(resC)
                addLog("Mail", string.format("Failed claiming gift #%s: %s", tostring(gift.Id), tostring(cErr)))
            end
            task.wait(0.2)
        end
    end
    return true, string.format("Claimed %d/%d inbox gifts", claimed, #list)
end

-- Portal Auto-Join Helpers (No pathfinding — direct CFrame teleport to empty 0/N portals)
local function parsePortalCapacity(modelName, model)
    local sizeAttr = model:GetAttribute("Size")
    if type(sizeAttr) == "number" and sizeAttr >= 1 and sizeAttr <= 4 then
        return math.floor(sizeAttr)
    end
    local prefix = tonumber(tostring(modelName):match("^S(%d+)_"))
    return prefix or 0
end

local function matchPortalGroup(groupName, modelName, parentFolderName)
    local n = tostring(modelName)
    if groupName == "Christmas Endless" then
        return parentFolderName == "Endless Christmas Lobby" or n:find("_Christmas.*_inf") ~= nil
    elseif groupName == "Christmas" then
        return n:find("_Christmas", 1, true) ~= nil and n:find("_inf", 1, true) == nil
    elseif groupName == "Event" then
        return n:find("_Event", 1, true) ~= nil
    elseif groupName == "Endless" then
        return n:find("_Endless", 1, true) ~= nil
    elseif groupName == "Normal" then
        return n:match("^S%d+_%d+$") ~= nil
    end
    return false
end

local function matchPortalSize(sizeFilter, cap)
    if sizeFilter == "Any Empty" then
        return cap >= 1 and cap <= 4
    elseif sizeFilter == "Solo (1P)" then
        return cap == 1
    elseif sizeFilter == "Duo (2P)" then
        return cap == 2
    elseif sizeFilter == "Trio (3P)" then
        return cap == 3
    elseif sizeFilter == "Squad (4P)" then
        return cap == 4
    end
    return true
end

local function getPortalBillboardOccupancy(model)
    local parsedCur, parsedMax = nil, nil
    local blockedText = false
    for _, desc in ipairs(model:GetDescendants()) do
        if desc:IsA("TextLabel") and desc.Visible then
            local txt = tostring(desc.Text or "")
            local lower = string.lower(txt)
            if lower:find("teleport", 1, true) or lower:find("start", 1, true) or lower:find("starting", 1, true) then
                blockedText = true
            end
            local cStr, mStr = txt:match("(%d+)%s*/%s*(%d+)")
            if cStr and mStr then
                parsedCur = tonumber(cStr)
                parsedMax = tonumber(mStr)
            end
        end
    end
    return parsedCur, parsedMax, blockedText
end

local function findPortalTouchTarget(model)
    for _, desc in ipairs(model:GetDescendants()) do
        if desc:IsA("TouchTransmitter") and desc.Parent and desc.Parent:IsA("BasePart") then
            return desc.Parent
        end
    end
    local beam = model:FindFirstChild("Beam")
    local tp = beam and beam:FindFirstChild("TouchPart")
    if tp and tp:IsA("BasePart") then
        return tp
    end
    for _, candidateName in ipairs({ "TouchPart", "Touchpart", "Touch", "Floor", "Multipart", "Pad" }) do
        local found = model:FindFirstChild(candidateName, true)
        if found and found:IsA("BasePart") then
            return found
        end
    end
    if model:IsA("Model") and model.PrimaryPart then
        return model.PrimaryPart
    end
    for _, desc in ipairs(model:GetDescendants()) do
        if desc:IsA("BasePart") then
            return desc
        end
    end
    return nil
end

local function isAnyOtherPlayerNearPoint(worldPos, radius)
    for _, plr in ipairs(Players:GetPlayers()) do
        if plr ~= LocalPlayer and plr.Character then
            local hrp = plr.Character:FindFirstChild("HumanoidRootPart")
            if hrp and (hrp.Position - worldPos).Magnitude <= radius then
                return true
            end
        end
    end
    return false
end

local function collectEmptyPortals(groupName, sizeFilter)
    local containers = {}
    local lobbyFolder = workspace:FindFirstChild("Lobby")
    local gameplay = lobbyFolder and lobbyFolder:FindFirstChild("Gameplay")
    local elevators = gameplay and gameplay:FindFirstChild("Elevators")
    if elevators then
        table.insert(containers, { folder = elevators, name = "Elevators" })
    end
    local xmasInf = workspace:FindFirstChild("Endless Christmas Lobby")
    if xmasInf then
        table.insert(containers, { folder = xmasInf, name = "Endless Christmas Lobby" })
    end

    local results = {}
    for _, box in ipairs(containers) do
        for _, child in ipairs(box.folder:GetChildren()) do
            if child:IsA("Model") and matchPortalGroup(groupName, child.Name, box.name) then
                local cap = parsePortalCapacity(child.Name, child)
                if matchPortalSize(sizeFilter, cap) then
                    local curCount, _, blockedText = getPortalBillboardOccupancy(child)
                    local touchPart = findPortalTouchTarget(child)
                    if touchPart and not blockedText and (curCount == nil or curCount == 0) then
                        local checkRadius = (curCount == 0) and 5.5 or 10
                        if not isAnyOtherPlayerNearPoint(touchPart.Position, checkRadius) then
                            table.insert(results, {
                                model = child,
                                name = child.Name,
                                cap = cap,
                                cur = curCount or 0,
                                touchPart = touchPart,
                            })
                        end
                    end
                end
            end
        end
    end

    table.sort(results, function(a, b)
        if a.cap ~= b.cap then
            return a.cap < b.cap
        end
        return a.name < b.name
    end)

    return results
end

local function getElevatorGuiState()
    local pg = LocalPlayer:FindFirstChildOfClass("PlayerGui")
    local elevGui = pg and pg:FindFirstChild("ElevatorExit")
    local exitBtn = elevGui and elevGui:FindFirstChild("ElevatorExitButton")
    local startBtn = elevGui and elevGui:FindFirstChild("ElevatorStartButton")
    local inElev = (exitBtn and exitBtn:IsA("GuiObject") and exitBtn.Visible == true)
        or (startBtn and startBtn:IsA("GuiObject") and startBtn.Visible == true)
    local amtLbl = startBtn and startBtn:FindFirstChild("Amount")
    local amtText = amtLbl and amtLbl:IsA("TextLabel") and amtLbl.Text or ""
    return inElev, amtText
end

local function teleportRootToPart(part)
    local char = LocalPlayer.Character
    local hrp = char and char:FindFirstChild("HumanoidRootPart")
    if not hrp or not part or not part.Parent then
        return false, "Character HumanoidRootPart or target missing"
    end
    hrp.AssemblyLinearVelocity = Vector3.zero
    hrp.CFrame = part.CFrame + Vector3.new(0, 3.2, 0)
    if type(firetouchinterest) == "function" then
        pcall(firetouchinterest, hrp, part, 0)
        task.wait(0.05)
        pcall(firetouchinterest, hrp, part, 1)
    end
    return true
end

local function tryEnterEmptyPortalOnce()
    if Hub.PortalBusy then
        return false, "Busy"
    end
    Hub.PortalBusy = true

    local okCall, resOk, resMsg = pcall(function()
        local alreadyIn, amtTxt = getElevatorGuiState()
        if alreadyIn then
            Hub.InPortal = true
            if Config.AutoStartElevator and ElevatorStartRemote then
                pcall(ElevatorStartRemote.FireServer, ElevatorStartRemote)
                addLog("Portal", "Already inside portal (" .. tostring(amtTxt) .. ") — sent ElevatorStart.")
            end
            return true, "Already inside portal"
        end

        -- If Christmas Endless portals are selected and player is at spawn, visit Christmas zone first so models stream in
        local portals = collectEmptyPortals(Config.PortalGroup, Config.PortalSize)
        if #portals == 0 and (Config.PortalGroup == "Christmas Endless" or Config.PortalGroup == "Christmas") then
            local char = LocalPlayer.Character
            local hrp = char and char:FindFirstChild("HumanoidRootPart")
            local xmasTP = workspace:FindFirstChild("Work") and workspace.Work:FindFirstChild("ChristmasTP")
            local xmasCF = ReplicatedStorage:GetAttribute("ChristmasLobbyCFrame")
            if hrp and xmasTP and xmasTP:IsA("BasePart") then
                addLog("Portal", "Streaming Christmas lobby via ChristmasTP...")
                teleportRootToPart(xmasTP)
                task.wait(0.9)
            elseif hrp and typeof(xmasCF) == "CFrame" then
                addLog("Portal", "Streaming Christmas lobby area...")
                hrp.CFrame = xmasCF
                task.wait(0.9)
            end
            portals = collectEmptyPortals(Config.PortalGroup, Config.PortalSize)
        end

        if #portals == 0 then
            return false, "No empty " .. Config.PortalGroup .. " (" .. Config.PortalSize .. ") portal found right now."
        end

        local target = portals[1]
        addLog("Portal", string.format("Teleporting into empty portal %s (%d/%d)...", target.name, target.cur, target.cap))
        local okTP, tpErr = teleportRootToPart(target.touchPart)
        if not okTP then
            return false, tpErr
        end

        local waitEnd = os.clock() + 1.8
        local entered = false
        while os.clock() < waitEnd and isAlive() do
            local inNow = getElevatorGuiState()
            if inNow then
                entered = true
                break
            end
            task.wait(0.1)
        end

        if entered then
            Hub.InPortal = true
            local _, nowAmt = getElevatorGuiState()
            local cNum = tonumber(tostring(nowAmt):match("^(%d+)/"))
            if cNum and cNum > 1 and Config.PortalSize == "Solo (1P)" and ElevatorExitRemote then
                pcall(ElevatorExitRemote.FireServer, ElevatorExitRemote)
                Hub.InPortal = false
                addLog("Portal", "Another player entered (" .. nowAmt .. ") — exited to retry Solo.")
                return false, "Portal got occupied (" .. nowAmt .. ")"
            end
            if Config.AutoStartElevator and ElevatorStartRemote then
                task.wait(0.25)
                pcall(ElevatorStartRemote.FireServer, ElevatorStartRemote)
                addLog("Portal", "Entered " .. target.name .. " and fired ElevatorStart!")
            else
                addLog("Portal", "Entered empty portal " .. target.name .. ".")
            end
            return true, "Entered " .. target.name
        end

        return false, "Teleported to " .. target.name .. " but Elevator UI did not open yet."
    end)

    Hub.PortalBusy = false
    if not okCall then
        return false, "Portal error: " .. tostring(resOk)
    end
    return resOk, resMsg
end

-- Clean Dark Palette UI (palette kept accessible for worker status colors)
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

local UI = {
    Pages = {},
    deleteControls = {},
}

local function setStatus(msg, col)
    if UI.StatusLabel then
        UI.StatusLabel.Text = tostring(msg)
        UI.StatusLabel.TextColor3 = col or C.Sub
    end
end
uiSetFooter = function(msg)
    if UI.StatusLabel then
        UI.StatusLabel.Text = tostring(msg)
        UI.StatusLabel.TextColor3 = C.Sub
    end
end

local function initUI()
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

local function makeDraggable(dragHandle, moveTarget, onEnd, onClickIfNoDrag)
    local dragging = false
    local dragInput = nil
    local startPos = nil
    local startFramePos = nil
    local maxMoveSq = 0

    trackConn(dragHandle.InputBegan:Connect(function(input)
        if input.UserInputType == Enum.UserInputType.MouseButton1 or input.UserInputType == Enum.UserInputType.Touch then
            dragging = true
            dragInput = input
            startPos = input.Position
            startFramePos = moveTarget.Position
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
            moveTarget.Position = UDim2.new(
                startFramePos.X.Scale,
                startFramePos.X.Offset + delta.X,
                startFramePos.Y.Scale,
                startFramePos.Y.Offset + delta.Y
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
                onEnd(moveTarget.Position)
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

    local WIN_W = 396
    local WIN_H = 516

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
        -- Auto-heal any legacy off-screen coordinates (e.g. from Scale=0.5 saves)
        Config.WindowX = defX
        Config.WindowY = defY
        saveLobbyConfig()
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

    local MiniPill = Instance.new("TextButton")
    MiniPill.Name = "MiniPill"
    MiniPill.Size = UDim2.fromOffset(210, 32)
    MiniPill.Position = UDim2.fromOffset(18, 74)
    MiniPill.BackgroundColor3 = C.Top
    MiniPill.TextColor3 = C.Text
    MiniPill.Font = Enum.Font.GothamMedium
    MiniPill.TextSize = 12
    MiniPill.Text = "FNTD Lobby • Idle"
    MiniPill.Visible = false
    MiniPill.AutoButtonColor = false
    MiniPill.Parent = ScreenGui
    addCorner(MiniPill, 16)
    addStroke(MiniPill, C.Accent, 1)
    UI.MiniPill = MiniPill

    makeDraggable(MiniPill, MiniPill, function(pos)
        local _, _, mx, my = getViewportBounds(210, 32)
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

    local HeaderBorder = Instance.new("Frame")
    HeaderBorder.Size = UDim2.new(1, 0, 0, 1)
    HeaderBorder.Position = UDim2.new(0, 0, 1, -1)
    HeaderBorder.BackgroundColor3 = C.Stroke
    HeaderBorder.BorderSizePixel = 0
    HeaderBorder.Parent = Header

    local TitleLabel = Instance.new("TextLabel")
    TitleLabel.BackgroundTransparency = 1
    TitleLabel.Position = UDim2.fromOffset(12, 0)
    TitleLabel.Size = UDim2.new(1, -125, 1, 0)
    TitleLabel.Font = Enum.Font.GothamBold
    TitleLabel.TextSize = 13
    TitleLabel.TextColor3 = C.Text
    TitleLabel.TextXAlignment = Enum.TextXAlignment.Left
    TitleLabel.Text = "FNTD • Lobby Hub"
    TitleLabel.Parent = Header

    local MinBtn = Instance.new("TextButton")
    MinBtn.Size = UDim2.fromOffset(30, 24)
    MinBtn.Position = UDim2.new(1, -104, 0.5, -12)
    MinBtn.BackgroundColor3 = C.Row
    MinBtn.Text = "-"
    MinBtn.TextColor3 = C.Text
    MinBtn.Font = Enum.Font.GothamBold
    MinBtn.TextSize = 14
    MinBtn.AutoButtonColor = true
    MinBtn.Parent = Header
    addCorner(MinBtn, 5)
    addStroke(MinBtn, C.Stroke, 1)

    local UnloadBtn = Instance.new("TextButton")
    UnloadBtn.Size = UDim2.fromOffset(62, 24)
    UnloadBtn.Position = UDim2.new(1, -70, 0.5, -12)
    UnloadBtn.BackgroundColor3 = Color3.fromRGB(68, 28, 32)
    UnloadBtn.Text = "Unload"
    UnloadBtn.TextColor3 = Color3.fromRGB(252, 165, 165)
    UnloadBtn.Font = Enum.Font.GothamBold
    UnloadBtn.TextSize = 11
    UnloadBtn.AutoButtonColor = true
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
        saveLobbyConfig()
    end)

    trackConn(MinBtn.MouseButton1Click:Connect(function()
        Hub.Minimized = true
        MainFrame.Visible = false
        MiniPill.Visible = true
    end))

    -- Segmented 4-Tab Bar (Summon | Mail | Portals | Logs)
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

    -- Status Footer
    local Footer = Instance.new("Frame")
    Footer.Size = UDim2.new(1, 0, 0, 26)
    Footer.Position = UDim2.new(0, 0, 1, -26)
    Footer.BackgroundColor3 = C.Top
    Footer.BorderSizePixel = 0
    Footer.Parent = MainFrame

    local FooterBorder = Instance.new("Frame")
    FooterBorder.Size = UDim2.new(1, 0, 0, 1)
    FooterBorder.BackgroundColor3 = C.Stroke
    FooterBorder.BorderSizePixel = 0
    FooterBorder.Parent = Footer

    local StatusLabel = Instance.new("TextLabel")
    StatusLabel.Size = UDim2.new(1, -20, 1, 0)
    StatusLabel.Position = UDim2.fromOffset(10, 0)
    StatusLabel.BackgroundTransparency = 1
    StatusLabel.Font = Enum.Font.GothamMedium
    StatusLabel.TextSize = 11
    StatusLabel.TextColor3 = C.Sub
    StatusLabel.TextXAlignment = Enum.TextXAlignment.Left
    StatusLabel.TextTruncate = Enum.TextTruncate.AtEnd
    StatusLabel.Text = "Ready."
    StatusLabel.Parent = Footer
    UI.StatusLabel = StatusLabel

    local tabPages = {}
    local tabButtons = {}

    local function switchTab(tabName)
        Hub.ActiveTab = tabName
        for name, p in pairs(tabPages) do
            local active = (name == tabName)
            p.Visible = active
            tabButtons[name].BackgroundColor3 = active and C.Accent or C.Top
            tabButtons[name].TextColor3 = active and Color3.new(1, 1, 1) or C.Sub
        end
    end

    local function createTabPage(tabName)
        local btn = Instance.new("TextButton")
        btn.Size = UDim2.new(0.25, -5, 0, 24)
        btn.BackgroundColor3 = C.Top
        btn.Font = Enum.Font.GothamBold
        btn.TextSize = 11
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
            switchTab(tabName)
        end))

        return page
    end

    UI.Pages.Summon = createTabPage("Summon")
    UI.Pages.Mail = createTabPage("Mail")
    UI.Pages.Portals = createTabPage("Portals")
    UI.Pages.Logs = createTabPage("Logs & Sys")
    switchTab("Summon")
end

-- Shared UI Helpers
local cardSeq = 0
local function createCard(parentPage, titleText)
    cardSeq = cardSeq + 1
    local card = Instance.new("Frame")
    card.LayoutOrder = cardSeq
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
        local lbl = Instance.new("TextLabel")
        lbl.LayoutOrder = 0
        lbl.Size = UDim2.new(1, 0, 0, 16)
        lbl.BackgroundTransparency = 1
        lbl.Font = Enum.Font.GothamBold
        lbl.TextSize = 11
        lbl.TextColor3 = C.Muted
        lbl.TextXAlignment = Enum.TextXAlignment.Left
        lbl.Text = string.upper(titleText)
        lbl.Parent = card
    end

    return card
end

local function addCheckRow(parent, labelText, initialState, onChanged, accentColor)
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
        local activeCol = accentColor or C.Green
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
        GetState = function()
            return state
        end,
    }
end

local function addCycleRow(parent, labelText, choices, initialValue, onChanged)
    local idx = 1
    for i, v in ipairs(choices) do
        if v == initialValue then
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
    btn.Size = UDim2.new(0.51, -8, 0, 22)
    btn.Position = UDim2.new(0.49, 0, 0.5, -11)
    btn.BackgroundColor3 = C.Top
    btn.Font = Enum.Font.GothamBold
    btn.TextSize = 11
    btn.TextColor3 = C.Accent
    btn.Text = tostring(choices[idx])
    btn.Parent = row
    addCorner(btn, 5)
    addStroke(btn, C.Stroke, 1)

    trackConn(btn.MouseButton1Click:Connect(function()
        idx = (idx % #choices) + 1
        btn.Text = tostring(choices[idx])
        if onChanged then
            onChanged(choices[idx])
        end
    end))

    return {
        Set = function(val)
            for i, v in ipairs(choices) do
                if v == val then
                    idx = i
                    btn.Text = tostring(v)
                    break
                end
            end
        end,
    }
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
    lbl.Size = UDim2.new(0.48, 0, 1, 0)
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

-- ==================== TAB 1: SUMMON ====================
local function performSummon(forcedCount)
    if not isAlive() then
        return false, "Unloaded"
    end
    if not HatchRemote then
        return false, "Hatch remote not found"
    end
    if Hub.HatchBusy then
        return false, "Busy"
    end

    local data = getPlayerData()
    local currName, balance = getBannerCurrencyInfo(Config.Banner, data)
    local prices = getBannerPrices(Config.Banner)
    local countArg, unitMinCost = resolveBatchCount(forcedCount or Config.BatchMode, balance, prices)

    if balance < unitMinCost then
        return false, "Insufficient " .. currName .. " (" .. formatNumber(balance) .. " < " .. tostring(math.ceil(unitMinCost)) .. ")"
    end

    Hub.HatchBusy = true
    local ok, res = pcall(HatchRemote.InvokeServer, HatchRemote, countArg, Config.Banner)
    Hub.HatchBusy = false

    if not ok then
        addLog("Summon", "Hatch RPC error: " .. tostring(res))
        return false, "Hatch error: " .. tostring(res)
    end

    if type(res) == "table" and #res > 0 then
        local hitTopTier = false
        local lastName = nil
        local lastRarity = ""
        for _, item in ipairs(res) do
            if type(item) == "table" and type(item.Name) == "string" then
                Hub.Stats.Hatched = Hub.Stats.Hatched + 1
                if item.IsShiny then
                    Hub.Stats.Shinies = Hub.Stats.Shinies + 1
                end
                local tDef = TowersConfig and TowersConfig.Towers and TowersConfig.Towers[item.Name]
                local rarity = (tDef and tDef.Rarity) or ""
                lastName = (item.IsShiny and "[Shiny] " or "") .. item.Name
                lastRarity = rarity
                if rarity == "Secret" or rarity == "Nightmare" or rarity == "Apex" then
                    Hub.Stats.Secrets = Hub.Stats.Secrets + 1
                    hitTopTier = true
                end
            end
        end
        if lastName then
            Hub.Stats.LastDrop = lastName .. (lastRarity ~= "" and (" (" .. lastRarity .. ")") or "")
        end
        if hitTopTier then
            addLog("Summon", "TOP TIER PULLED: " .. tostring(Hub.Stats.LastDrop))
        end
        if hitTopTier and Config.StopOnTopTier and Config.AutoSummon then
            Config.AutoSummon = false
            saveLobbyConfig()
            if UI.autoSummonCheck then
                UI.autoSummonCheck.SetState(false)
            end
            return true, "Stopped on top tier: " .. Hub.Stats.LastDrop
        end
        return true, "Hatched " .. tostring(#res) .. "x (" .. tostring(lastName or Config.Banner) .. ")"
    end

    return false, "Server returned empty hatch result"
end
UI.performSummon = performSummon

local function buildSummonTab(SummonPage)
local BalanceCard = createCard(SummonPage, "Balances & Secret Pity")

local BalanceLabel = Instance.new("TextLabel")
BalanceLabel.Size = UDim2.new(1, 0, 0, 18)
BalanceLabel.BackgroundTransparency = 1
BalanceLabel.Font = Enum.Font.GothamBold
BalanceLabel.TextSize = 12
BalanceLabel.TextColor3 = C.Text
BalanceLabel.TextXAlignment = Enum.TextXAlignment.Left
BalanceLabel.Text = "Tokens: --  |  Medals: --  |  Cookies: --"
BalanceLabel.Parent = BalanceCard
UI.BalanceLabel = BalanceLabel

local PityLabel = Instance.new("TextLabel")
PityLabel.Size = UDim2.new(1, 0, 0, 16)
PityLabel.BackgroundTransparency = 1
PityLabel.Font = Enum.Font.GothamMedium
PityLabel.TextSize = 11
PityLabel.TextColor3 = C.Amber
PityLabel.TextXAlignment = Enum.TextXAlignment.Left
PityLabel.Text = "Secret Pity (Normal): 0 / 500"
PityLabel.Parent = BalanceCard
UI.PityLabel = PityLabel

local DropSummaryLabel = Instance.new("TextLabel")
DropSummaryLabel.Size = UDim2.new(1, 0, 0, 16)
DropSummaryLabel.BackgroundTransparency = 1
DropSummaryLabel.Font = Enum.Font.GothamMedium
DropSummaryLabel.TextSize = 11
DropSummaryLabel.TextColor3 = C.Sub
DropSummaryLabel.TextXAlignment = Enum.TextXAlignment.Left
DropSummaryLabel.TextTruncate = Enum.TextTruncate.AtEnd
DropSummaryLabel.Text = "Session: 0 pulled | Last: None"
DropSummaryLabel.Parent = BalanceCard
UI.DropSummaryLabel = DropSummaryLabel

local SummonCard = createCard(SummonPage, "Auto Summon")

addCycleRow(SummonCard, "Banner", { "Normal", "Military", "Christmas" }, Config.Banner, function(val)
    Config.Banner = val
    saveLobbyConfig()
    addLog("Summon", "Switched banner -> " .. val)
end)

addCycleRow(SummonCard, "Hatch Amount", { "Auto Best", "50x", "10x", "1x", "Max" }, Config.BatchMode, function(val)
    Config.BatchMode = val
    saveLobbyConfig()
end)

addStepperRow(SummonCard, "Summon Delay", 0.15, 3.00, 0.05, Config.DelaySec, function(v)
    return string.format("%.2fs", v)
end, function(val)
    Config.DelaySec = val
    saveLobbyConfig()
end)

local autoSummonCheck = addCheckRow(SummonCard, "Auto Summon Enabled", Config.AutoSummon, function(state)
    Config.AutoSummon = state
    saveLobbyConfig()
    addLog("Summon", state and ("Auto Summon started (" .. Config.Banner .. ")") or "Auto Summon paused.")
end, C.Green)
UI.autoSummonCheck = autoSummonCheck

addCheckRow(SummonCard, "Stop on Secret / Nightmare", Config.StopOnTopTier, function(state)
    Config.StopOnTopTier = state
    saveLobbyConfig()
end, C.Amber)

local QuickRow = Instance.new("Frame")
QuickRow.Size = UDim2.new(1, 0, 0, 28)
QuickRow.BackgroundTransparency = 1
QuickRow.Parent = SummonCard

local QuickLayout = Instance.new("UIListLayout")
QuickLayout.FillDirection = Enum.FillDirection.Horizontal
QuickLayout.HorizontalAlignment = Enum.HorizontalAlignment.Center
QuickLayout.Padding = UDim.new(0, 6)
QuickLayout.Parent = QuickRow

for _, btnSpec in ipairs({
    { Label = "Hatch 1x", Arg = "1x" },
    { Label = "Hatch 10x", Arg = "10x" },
    { Label = "Hatch 50x", Arg = "50x" },
}) do
    local b = Instance.new("TextButton")
    b.Size = UDim2.new(0.333, -4, 1, 0)
    b.BackgroundColor3 = C.Row
    b.Font = Enum.Font.GothamBold
    b.TextSize = 11
    b.TextColor3 = C.Text
    b.Text = btnSpec.Label
    b.Parent = QuickRow
    addCorner(b, 5)
    addStroke(b, C.Stroke, 1)

    trackConn(b.MouseButton1Click:Connect(function()
        spawnTracked(function()
            local ok, msg = performSummon(btnSpec.Arg)
            addLog("Summon", msg)
            setStatus(msg, ok and C.Green or C.Amber)
        end)
    end))
end

local DeleteCard = createCard(SummonPage, "Auto-Delete Rarities")
local deleteRarities = detectAutoDeleteRarities()

local DeleteGrid = Instance.new("Frame")
DeleteGrid.Size = UDim2.new(1, 0, 0, 0)
DeleteGrid.AutomaticSize = Enum.AutomaticSize.Y
DeleteGrid.BackgroundTransparency = 1
DeleteGrid.Parent = DeleteCard

local GridLayout = Instance.new("UIGridLayout")
GridLayout.CellSize = UDim2.new(0.5, -4, 0, 28)
GridLayout.CellPadding = UDim2.fromOffset(6, 6)
GridLayout.SortOrder = Enum.SortOrder.LayoutOrder
GridLayout.Parent = DeleteGrid

for i, rarityName in ipairs(deleteRarities) do
    local cell = Instance.new("TextButton")
    cell.LayoutOrder = i
    cell.BackgroundColor3 = C.Row
    cell.Text = ""
    cell.AutoButtonColor = false
    cell.Parent = DeleteGrid
    addCorner(cell, 5)
    local cellStroke = addStroke(cell, C.Stroke, 1)

    local lbl = Instance.new("TextLabel")
    lbl.Size = UDim2.new(1, -26, 1, 0)
    lbl.Position = UDim2.fromOffset(8, 0)
    lbl.BackgroundTransparency = 1
    lbl.Font = Enum.Font.GothamMedium
    lbl.TextSize = 11
    lbl.TextColor3 = C.Text
    lbl.TextXAlignment = Enum.TextXAlignment.Left
    lbl.Text = rarityName
    lbl.Parent = cell

    local dot = Instance.new("Frame")
    dot.Size = UDim2.fromOffset(14, 14)
    dot.Position = UDim2.new(1, -20, 0.5, -7)
    dot.BackgroundColor3 = C.Bg
    dot.BorderSizePixel = 0
    dot.Parent = cell
    addCorner(dot, 4)
    addStroke(dot, C.Stroke, 1)

    local dotMark = Instance.new("TextLabel")
    dotMark.Size = UDim2.fromScale(1, 1)
    dotMark.BackgroundTransparency = 1
    dotMark.Font = Enum.Font.GothamBold
    dotMark.TextSize = 10
    dotMark.TextColor3 = Color3.new(1, 1, 1)
    dotMark.Text = ""
    dotMark.Parent = dot

    UI.deleteControls[rarityName] = function(enabled)
        if enabled then
            dot.BackgroundColor3 = C.Red
            dotMark.Text = "✓"
            cellStroke.Color = Color3.fromRGB(127, 45, 50)
        else
            dot.BackgroundColor3 = C.Bg
            dotMark.Text = ""
            cellStroke.Color = C.Stroke
        end
    end

    trackConn(cell.MouseButton1Click:Connect(function()
        if AutoDeleteRemote then
            pcall(AutoDeleteRemote.FireServer, AutoDeleteRemote, rarityName)
            addLog("Summon", "Toggled Auto-Delete: " .. rarityName)
        else
            addLog("Summon", "AutoDelete remote missing!")
        end
    end))
end
end

-- ==================== TAB 2: MAILBOX (Почта / Send Gifts) ====================
local function buildMailTab(MailPage)
local MailTargetCard = createCard(MailPage, "Recipient & Requirements")

local MailReqLabel = Instance.new("TextLabel")
MailReqLabel.Size = UDim2.new(1, 0, 0, 16)
MailReqLabel.BackgroundTransparency = 1
MailReqLabel.Font = Enum.Font.GothamBold
MailReqLabel.TextSize = 11
MailReqLabel.TextColor3 = C.Amber
MailReqLabel.TextXAlignment = Enum.TextXAlignment.Left
MailReqLabel.Text = "Wins: --/10 • Cooldown: Ready"
MailReqLabel.Parent = MailTargetCard
UI.MailReqLabel = MailReqLabel

local RecipientRow = Instance.new("Frame")
RecipientRow.Size = UDim2.new(1, 0, 0, 30)
RecipientRow.BackgroundTransparency = 1
RecipientRow.Parent = MailTargetCard

local RecipientBox = Instance.new("TextBox")
RecipientBox.Size = UDim2.new(1, -76, 1, 0)
RecipientBox.BackgroundColor3 = C.Bg
RecipientBox.Font = Enum.Font.GothamMedium
RecipientBox.TextSize = 12
RecipientBox.TextColor3 = C.Text
RecipientBox.PlaceholderText = "Recipient username (stays saved)..."
RecipientBox.PlaceholderColor3 = C.Muted
RecipientBox.ClearTextOnFocus = false
RecipientBox.Text = Config.MailRecipient
RecipientBox.Parent = RecipientRow
addCorner(RecipientBox, 5)
addStroke(RecipientBox, C.Stroke, 1)
UI.RecipientBox = RecipientBox

local LookupBtn = Instance.new("TextButton")
LookupBtn.Size = UDim2.fromOffset(70, 30)
LookupBtn.Position = UDim2.new(1, -70, 0, 0)
LookupBtn.BackgroundColor3 = Color3.fromRGB(30, 58, 108)
LookupBtn.Font = Enum.Font.GothamBold
LookupBtn.TextSize = 11
LookupBtn.TextColor3 = Color3.new(1, 1, 1)
LookupBtn.Text = "Find"
LookupBtn.Parent = RecipientRow
addCorner(LookupBtn, 5)
addStroke(LookupBtn, C.Accent, 1)

local ResolvedLabel = Instance.new("TextLabel")
ResolvedLabel.Size = UDim2.new(1, 0, 0, 16)
ResolvedLabel.BackgroundTransparency = 1
ResolvedLabel.Font = Enum.Font.GothamMedium
ResolvedLabel.TextSize = 11
ResolvedLabel.TextColor3 = C.Sub
ResolvedLabel.TextXAlignment = Enum.TextXAlignment.Left
ResolvedLabel.Text = "Target: Not looked up yet"
ResolvedLabel.Parent = MailTargetCard
UI.ResolvedLabel = ResolvedLabel

trackConn(RecipientBox:GetPropertyChangedSignal("Text"):Connect(function()
    local cur = tostring(RecipientBox.Text)
    Config.MailRecipient = cur
    if Hub.ResolvedRecipient and string.lower(cur) ~= string.lower(Hub.ResolvedRecipient.Name) then
        Hub.ResolvedRecipient = nil
        ResolvedLabel.Text = "Target: Click Find (or Send) to verify user"
        ResolvedLabel.TextColor3 = C.Sub
    end
end))

trackConn(RecipientBox.FocusLost:Connect(function()
    saveLobbyConfig()
    local trimmed = RecipientBox.Text:gsub("^%s+", ""):gsub("%s+$", "")
    if trimmed ~= "" and (not Hub.ResolvedRecipient or string.lower(Hub.ResolvedRecipient.Name) ~= string.lower(trimmed)) then
        spawnTracked(function()
            local ok, res = lookupRecipient(trimmed)
            if ok and type(res) == "table" then
                RecipientBox.Text = res.Name
                ResolvedLabel.Text = string.format("Verified: %s (ID: %s)", res.Name, tostring(res.UserId))
                ResolvedLabel.TextColor3 = C.Green
            else
                ResolvedLabel.Text = "Lookup: " .. tostring(res)
                ResolvedLabel.TextColor3 = C.Red
            end
        end)
    end
end))

trackConn(LookupBtn.MouseButton1Click:Connect(function()
    spawnTracked(function()
        local ok, res = lookupRecipient(RecipientBox.Text)
        if ok and type(res) == "table" then
            RecipientBox.Text = res.Name
            ResolvedLabel.Text = string.format("Verified: %s (ID: %s)", res.Name, tostring(res.UserId))
            ResolvedLabel.TextColor3 = C.Green
            setStatus("Recipient verified: " .. res.Name, C.Green)
        else
            ResolvedLabel.Text = "Error: " .. tostring(res)
            ResolvedLabel.TextColor3 = C.Red
            setStatus("Lookup error: " .. tostring(res), C.Red)
        end
    end)
end))

local MailPickCard = createCard(MailPage, "Select Item / Unit / Currency To Send")

addCycleRow(MailPickCard, "Category", MAIL_CATEGORIES, Config.MailCategory, function(val)
    Config.MailCategory = val
    Hub.SelectedMailEntry = nil
    saveLobbyConfig()
    uiRefreshMailList()
    uiRefreshMailSelected()
end)

local MailSearchRow = Instance.new("Frame")
MailSearchRow.Size = UDim2.new(1, 0, 0, 28)
MailSearchRow.BackgroundTransparency = 1
MailSearchRow.Parent = MailPickCard

local MailSearchBox = Instance.new("TextBox")
MailSearchBox.Size = UDim2.new(1, -76, 1, 0)
MailSearchBox.BackgroundColor3 = C.Bg
MailSearchBox.Font = Enum.Font.GothamMedium
MailSearchBox.TextSize = 11
MailSearchBox.TextColor3 = C.Text
MailSearchBox.PlaceholderText = "Search inventory..."
MailSearchBox.PlaceholderColor3 = C.Muted
MailSearchBox.ClearTextOnFocus = false
MailSearchBox.Text = ""
MailSearchBox.Parent = MailSearchRow
addCorner(MailSearchBox, 5)
addStroke(MailSearchBox, C.Stroke, 1)

local MailRefreshBtn = Instance.new("TextButton")
MailRefreshBtn.Size = UDim2.fromOffset(70, 28)
MailRefreshBtn.Position = UDim2.new(1, -70, 0, 0)
MailRefreshBtn.BackgroundColor3 = C.Row
MailRefreshBtn.Font = Enum.Font.GothamBold
MailRefreshBtn.TextSize = 11
MailRefreshBtn.TextColor3 = C.Text
MailRefreshBtn.Text = "Refresh"
MailRefreshBtn.Parent = MailSearchRow
addCorner(MailRefreshBtn, 5)
addStroke(MailRefreshBtn, C.Stroke, 1)

local MailList = Instance.new("ScrollingFrame")
MailList.Size = UDim2.new(1, 0, 0, 128)
MailList.BackgroundColor3 = C.Bg
MailList.BorderSizePixel = 0
MailList.ScrollBarThickness = 4
MailList.ScrollBarImageColor3 = C.Stroke
MailList.CanvasSize = UDim2.fromOffset(0, 0)
MailList.AutomaticCanvasSize = Enum.AutomaticSize.Y
MailList.Parent = MailPickCard
addCorner(MailList, 6)
addStroke(MailList, C.Stroke, 1)

local MailListPad = Instance.new("UIPadding")
MailListPad.PaddingTop = UDim.new(0, 4)
MailListPad.PaddingBottom = UDim.new(0, 4)
MailListPad.PaddingLeft = UDim.new(0, 4)
MailListPad.PaddingRight = UDim.new(0, 4)
MailListPad.Parent = MailList

local MailListLayout = Instance.new("UIListLayout")
MailListLayout.SortOrder = Enum.SortOrder.LayoutOrder
MailListLayout.Padding = UDim.new(0, 3)
MailListLayout.Parent = MailList

local MailSendCard = createCard(MailPage, "Send Selected Gift (1 Stack Per Send)")

local SelectedItemLabel = Instance.new("TextLabel")
SelectedItemLabel.Size = UDim2.new(1, 0, 0, 18)
SelectedItemLabel.BackgroundTransparency = 1
SelectedItemLabel.Font = Enum.Font.GothamBold
SelectedItemLabel.TextSize = 11
SelectedItemLabel.TextColor3 = C.Amber
SelectedItemLabel.TextXAlignment = Enum.TextXAlignment.Left
SelectedItemLabel.TextTruncate = Enum.TextTruncate.AtEnd
SelectedItemLabel.Text = "Selected: None (pick something above)"
SelectedItemLabel.Parent = MailSendCard

local AmtMsgRow = Instance.new("Frame")
AmtMsgRow.Size = UDim2.new(1, 0, 0, 28)
AmtMsgRow.BackgroundTransparency = 1
AmtMsgRow.Parent = MailSendCard

local AmountBox = Instance.new("TextBox")
AmountBox.Size = UDim2.fromOffset(82, 28)
AmountBox.BackgroundColor3 = C.Bg
AmountBox.Font = Enum.Font.GothamBold
AmountBox.TextSize = 11
AmountBox.TextColor3 = C.Text
AmountBox.PlaceholderText = "Amt"
AmountBox.Text = "1"
AmountBox.ClearTextOnFocus = false
AmountBox.Parent = AmtMsgRow
addCorner(AmountBox, 5)
addStroke(AmountBox, C.Stroke, 1)

local MaxAmtBtn = Instance.new("TextButton")
MaxAmtBtn.Size = UDim2.fromOffset(44, 28)
MaxAmtBtn.Position = UDim2.fromOffset(86, 0)
MaxAmtBtn.BackgroundColor3 = C.Row
MaxAmtBtn.Font = Enum.Font.GothamBold
MaxAmtBtn.TextSize = 11
MaxAmtBtn.TextColor3 = C.Accent
MaxAmtBtn.Text = "Max"
MaxAmtBtn.Parent = AmtMsgRow
addCorner(MaxAmtBtn, 5)
addStroke(MaxAmtBtn, C.Stroke, 1)

local MailMsgBox = Instance.new("TextBox")
MailMsgBox.Size = UDim2.new(1, -136, 1, 0)
MailMsgBox.Position = UDim2.fromOffset(136, 0)
MailMsgBox.BackgroundColor3 = C.Bg
MailMsgBox.Font = Enum.Font.GothamMedium
MailMsgBox.TextSize = 11
MailMsgBox.TextColor3 = C.Text
MailMsgBox.PlaceholderText = "Optional note (<=100 chars)"
MailMsgBox.PlaceholderColor3 = C.Muted
MailMsgBox.ClearTextOnFocus = false
MailMsgBox.Text = Config.MailMessage
MailMsgBox.Parent = AmtMsgRow
addCorner(MailMsgBox, 5)
addStroke(MailMsgBox, C.Stroke, 1)

trackConn(AmountBox:GetPropertyChangedSignal("Text"):Connect(function()
    local digits = AmountBox.Text:gsub("%D", ""):sub(1, 9)
    if digits ~= AmountBox.Text then
        AmountBox.Text = digits
    end
end))

trackConn(MaxAmtBtn.MouseButton1Click:Connect(function()
    if Hub.SelectedMailEntry then
        AmountBox.Text = tostring(Hub.SelectedMailEntry.Max or 1)
    else
        addLog("Mail", "Add stuff first — select an item, unit, or currency.")
        setStatus("Add stuff first!", C.Amber)
    end
end))

trackConn(MailMsgBox.FocusLost:Connect(function()
    Config.MailMessage = MailMsgBox.Text:sub(1, getMailLimits().MaxMessageLength)
    MailMsgBox.Text = Config.MailMessage
    saveLobbyConfig()
end))

local MailActionRow = Instance.new("Frame")
MailActionRow.Size = UDim2.new(1, 0, 0, 30)
MailActionRow.BackgroundTransparency = 1
MailActionRow.Parent = MailSendCard

local SendGiftBtn = Instance.new("TextButton")
SendGiftBtn.Size = UDim2.new(0.56, -3, 1, 0)
SendGiftBtn.BackgroundColor3 = Color3.fromRGB(22, 101, 52)
SendGiftBtn.Font = Enum.Font.GothamBold
SendGiftBtn.TextSize = 12
SendGiftBtn.TextColor3 = Color3.new(1, 1, 1)
SendGiftBtn.Text = "Send Gift"
SendGiftBtn.Parent = MailActionRow
addCorner(SendGiftBtn, 6)
addStroke(SendGiftBtn, C.Green, 1)

local ClaimInboxBtn = Instance.new("TextButton")
ClaimInboxBtn.Size = UDim2.new(0.44, -3, 1, 0)
ClaimInboxBtn.Position = UDim2.new(0.56, 3, 0, 0)
ClaimInboxBtn.BackgroundColor3 = C.Row
ClaimInboxBtn.Font = Enum.Font.GothamBold
ClaimInboxBtn.TextSize = 11
ClaimInboxBtn.TextColor3 = C.Text
ClaimInboxBtn.Text = "Claim All Inbox"
ClaimInboxBtn.Parent = MailActionRow
addCorner(ClaimInboxBtn, 6)
addStroke(ClaimInboxBtn, C.Stroke, 1)

uiRefreshMailSelected = function()
    if not isAlive() then
        return
    end
    local sel = Hub.SelectedMailEntry
    if not sel then
        SelectedItemLabel.Text = "Selected: None (pick something above)"
        SelectedItemLabel.TextColor3 = C.Amber
        AmountBox.Text = "1"
        return
    end
    SelectedItemLabel.Text = string.format("Selected: %s (Max: %s)", sel.DisplayName, formatNumber(sel.Max))
    SelectedItemLabel.TextColor3 = C.Green
    local curAmt = math.clamp(tonumber(AmountBox.Text) or 1, 1, math.max(1, sel.Max))
    AmountBox.Text = tostring(curAmt)
end

uiRefreshMailList = function()
    if not isAlive() then
        return
    end
    for _, ch in ipairs(MailList:GetChildren()) do
        if ch:IsA("GuiObject") then
            ch:Destroy()
        end
    end

    Hub.MailEntries = buildMailEntries(Config.MailCategory, MailSearchBox.Text)
    local keptSel = nil
    for i, entry in ipairs(Hub.MailEntries) do
        if Hub.SelectedMailEntry and isSameMailEntry(entry, Hub.SelectedMailEntry) then
            keptSel = entry
        end
        local isSel = (keptSel == entry)

        local btn = Instance.new("TextButton")
        btn.LayoutOrder = i
        btn.Size = UDim2.new(1, -6, 0, 24)
        btn.BackgroundColor3 = isSel and Color3.fromRGB(30, 58, 108) or C.Row
        btn.AutoButtonColor = false
        btn.Text = ""
        btn.Parent = MailList
        addCorner(btn, 4)

        local left = Instance.new("TextLabel")
        left.Size = UDim2.new(1, -66, 1, 0)
        left.Position = UDim2.fromOffset(6, 0)
        left.BackgroundTransparency = 1
        left.Font = Enum.Font.GothamMedium
        left.TextSize = 11
        left.TextColor3 = isSel and Color3.new(1, 1, 1) or C.Text
        left.TextXAlignment = Enum.TextXAlignment.Left
        left.TextTruncate = Enum.TextTruncate.AtEnd
        left.Text = string.format("[%s] %s", tostring(entry.Rarity or entry.Kind), entry.DisplayName)
        left.Parent = btn

        local right = Instance.new("TextLabel")
        right.Size = UDim2.fromOffset(58, 24)
        right.Position = UDim2.new(1, -62, 0, 0)
        right.BackgroundTransparency = 1
        right.Font = Enum.Font.GothamBold
        right.TextSize = 11
        right.TextColor3 = C.Sub
        right.TextXAlignment = Enum.TextXAlignment.Right
        right.Text = "x" .. formatNumber(entry.Max)
        right.Parent = btn

        trackConn(btn.MouseButton1Click:Connect(function()
            Hub.SelectedMailEntry = entry
            AmountBox.Text = "1"
            uiRefreshMailList()
            uiRefreshMailSelected()
        end))
    end

    Hub.SelectedMailEntry = keptSel
    if #Hub.MailEntries == 0 then
        local empty = Instance.new("TextLabel")
        empty.Size = UDim2.new(1, 0, 0, 28)
        empty.BackgroundTransparency = 1
        empty.Font = Enum.Font.GothamMedium
        empty.TextSize = 11
        empty.TextColor3 = C.Muted
        empty.TextWrapped = true
        empty.Text = Config.MailCategory == "Units"
            and "No sendable units (Locked & Equipped units are excluded)."
            or ("No sendable " .. Config.MailCategory .. " found.")
        empty.Parent = MailList
    end
end

trackConn(MailSearchBox:GetPropertyChangedSignal("Text"):Connect(uiRefreshMailList))
trackConn(MailRefreshBtn.MouseButton1Click:Connect(function()
    uiRefreshMailList()
    uiRefreshMailSelected()
    addLog("Mail", "Refreshed inventory list (" .. tostring(#Hub.MailEntries) .. " entries in " .. Config.MailCategory .. ").")
end))

trackConn(SendGiftBtn.MouseButton1Click:Connect(function()
    if Hub.MailBusy then
        return
    end
    -- Validate empty item selection first ("if empty say add stuff")
    local sel = Hub.SelectedMailEntry
    if not sel then
        addLog("Mail", "Add stuff first — select a unit, item, present, or currency before sending.")
        setStatus("Add stuff first! Pick something to send.", C.Amber)
        return
    end

    local recipientText = RecipientBox.Text:gsub("^%s+", ""):gsub("%s+$", "")
    if recipientText == "" then
        addLog("Mail", "Enter a recipient username first.")
        setStatus("Enter recipient username first.", C.Amber)
        return
    end

    local data = getPlayerData()
    local limits = getMailLimits()
    local wins = data and (tonumber(data.Wins) or 0) or 0
    if wins < limits.MinWins then
        local need = limits.MinWins - wins
        local msg = string.format("Blocked by game: win %d more game(s) to send gifts (%d/%d).", need, wins, limits.MinWins)
        addLog("Mail", msg)
        setStatus(msg, C.Red)
        return
    end

    local sinceLast = os.clock() - (Hub.LastMailSentAt or 0)
    if Hub.LastMailSentAt > 0 and sinceLast < limits.SendCooldown then
        local waitLeft = math.ceil(limits.SendCooldown - sinceLast)
        local msg = string.format("Send cooldown active (%ds remaining).", waitLeft)
        addLog("Mail", msg)
        setStatus(msg, C.Amber)
        return
    end

    if not MailSendRemote then
        addLog("Mail", "Mailbox.Send remote not found.")
        setStatus("Mailbox.Send remote missing.", C.Red)
        return
    end

    Hub.MailBusy = true
    SendGiftBtn.Text = "Sending..."

    spawnTracked(function()
        local target = Hub.ResolvedRecipient
        if not target or string.lower(target.Name) ~= string.lower(recipientText) then
            local okL, resL = lookupRecipient(recipientText)
            if okL and type(resL) == "table" then
                target = resL
                RecipientBox.Text = resL.Name
                ResolvedLabel.Text = string.format("Verified: %s (ID: %s)", resL.Name, tostring(resL.UserId))
                ResolvedLabel.TextColor3 = C.Green
            else
                ResolvedLabel.Text = "Error: " .. tostring(resL)
                ResolvedLabel.TextColor3 = C.Red
                Hub.MailBusy = false
                SendGiftBtn.Text = "Send Gift"
                setStatus("Send aborted: " .. tostring(resL), C.Red)
                return
            end
        end

        local sendAmt = math.clamp(math.floor(tonumber(AmountBox.Text) or 1), 1, math.max(1, sel.Max))
        local note = tostring(MailMsgBox.Text or ""):sub(1, limits.MaxMessageLength)
        Config.MailMessage = note
        saveLobbyConfig()

        local payload = {
            Recipient = target.UserId,
            Kind = sel.Kind,
            Key = sel.Key,
            Amount = sendAmt,
            Message = note,
        }

        addLog("Mail", string.format("Sending %s x%d (%s) to %s...", sel.DisplayName, sendAmt, sel.Kind, target.Name))
        local okS, resS = pcall(MailSendRemote.InvokeServer, MailSendRemote, payload)

        Hub.MailBusy = false
        SendGiftBtn.Text = "Send Gift"

        if okS and type(resS) == "table" and resS.Ok then
            Hub.LastMailSentAt = os.clock()
            Hub.Stats.SentGifts = Hub.Stats.SentGifts + 1
            local okMsg = tostring(resS.Message or "Sent!")
            addLog("Mail", string.format("SUCCESS -> %s: %s", target.Name, okMsg))
            setStatus("Sent " .. sel.DisplayName .. " x" .. tostring(sendAmt) .. " to " .. target.Name, C.Green)
            Hub.SelectedMailEntry = nil
            task.delay(0.35, function()
                if isAlive() then
                    uiRefreshMailList()
                    uiRefreshMailSelected()
                    uiRefreshDisplay()
                end
            end)
        else
            local errMsg = (okS and type(resS) == "table" and resS.Error) or tostring(resS)
            addLog("Mail", "FAILED: " .. tostring(errMsg))
            setStatus("Mail Error: " .. tostring(errMsg), C.Red)
        end
    end)
end))

trackConn(ClaimInboxBtn.MouseButton1Click:Connect(function()
    spawnTracked(function()
        ClaimInboxBtn.Text = "Claiming..."
        local ok, msg = claimAllInboxGifts()
        ClaimInboxBtn.Text = "Claim All Inbox"
        setStatus(msg, ok and C.Green or C.Amber)
        uiRefreshMailList()
        uiRefreshDisplay()
    end)
end))
end

-- ==================== TAB 3: PORTALS (No Pathfinding, Empty Portals Only) ====================
local function buildPortalsTab(PortalsPage)
local PortalCfgCard = createCard(PortalsPage, "Event & Match Portal Auto-Join")

local PortalStateLabel = Instance.new("TextLabel")
PortalStateLabel.Size = UDim2.new(1, 0, 0, 18)
PortalStateLabel.BackgroundTransparency = 1
PortalStateLabel.Font = Enum.Font.GothamBold
PortalStateLabel.TextSize = 11
PortalStateLabel.TextColor3 = C.Sub
PortalStateLabel.TextXAlignment = Enum.TextXAlignment.Left
PortalStateLabel.Text = "Portal Status: Not in portal"
PortalStateLabel.Parent = PortalCfgCard
UI.PortalStateLabel = PortalStateLabel

addCycleRow(PortalCfgCard, "Portal Type", PORTAL_GROUPS, Config.PortalGroup, function(val)
    Config.PortalGroup = val
    saveLobbyConfig()
    addLog("Portal", "Selected portal group -> " .. val)
end)

addCycleRow(PortalCfgCard, "Empty Slot Size", PORTAL_SIZES, Config.PortalSize, function(val)
    Config.PortalSize = val
    saveLobbyConfig()
end)

addCheckRow(PortalCfgCard, "Auto-Start Elevator On Enter", Config.AutoStartElevator, function(state)
    Config.AutoStartElevator = state
    saveLobbyConfig()
    if state and getElevatorGuiState() and ElevatorStartRemote then
        Hub.LastAutoStartAt = os.clock()
        pcall(ElevatorStartRemote.FireServer, ElevatorStartRemote)
        addLog("Portal", "Already inside portal — sent ElevatorStart.")
    end
end, C.Accent)

local autoPortalCheck = addCheckRow(PortalCfgCard, "Auto-Join Empty Portal (Loop)", Config.AutoJoinPortal, function(state)
    Config.AutoJoinPortal = state
    saveLobbyConfig()
    addLog("Portal", state and ("Auto-Join enabled (" .. Config.PortalGroup .. ", " .. Config.PortalSize .. ")") or "Auto-Join paused.")
    if state and Config.AutoStartElevator and getElevatorGuiState() and ElevatorStartRemote then
        Hub.LastAutoStartAt = os.clock()
        pcall(ElevatorStartRemote.FireServer, ElevatorStartRemote)
        addLog("Portal", "Already inside portal — sent ElevatorStart.")
    end
end, C.Green)

local PortalBtnRow = Instance.new("Frame")
PortalBtnRow.Size = UDim2.new(1, 0, 0, 30)
PortalBtnRow.BackgroundTransparency = 1
PortalBtnRow.Parent = PortalCfgCard

local TpOnceBtn = Instance.new("TextButton")
TpOnceBtn.Size = UDim2.new(0.62, -3, 1, 0)
TpOnceBtn.BackgroundColor3 = Color3.fromRGB(30, 58, 108)
TpOnceBtn.Font = Enum.Font.GothamBold
TpOnceBtn.TextSize = 11
TpOnceBtn.TextColor3 = Color3.new(1, 1, 1)
TpOnceBtn.Text = "Teleport Empty Portal"
TpOnceBtn.Parent = PortalBtnRow
addCorner(TpOnceBtn, 5)
addStroke(TpOnceBtn, C.Accent, 1)

local ExitPortalBtn = Instance.new("TextButton")
ExitPortalBtn.Size = UDim2.new(0.38, -3, 1, 0)
ExitPortalBtn.Position = UDim2.new(0.62, 3, 0, 0)
ExitPortalBtn.BackgroundColor3 = Color3.fromRGB(68, 28, 32)
ExitPortalBtn.Font = Enum.Font.GothamBold
ExitPortalBtn.TextSize = 11
ExitPortalBtn.TextColor3 = Color3.fromRGB(252, 165, 165)
ExitPortalBtn.Text = "Exit Portal"
ExitPortalBtn.Parent = PortalBtnRow
addCorner(ExitPortalBtn, 5)
addStroke(ExitPortalBtn, Color3.fromRGB(127, 45, 50), 1)

trackConn(TpOnceBtn.MouseButton1Click:Connect(function()
    spawnTracked(function()
        local ok, msg = tryEnterEmptyPortalOnce()
        setStatus(msg, ok and C.Green or C.Amber)
    end)
end))

trackConn(ExitPortalBtn.MouseButton1Click:Connect(function()
    Config.AutoJoinPortal = false
    autoPortalCheck.SetState(false)
    saveLobbyConfig()
    if ElevatorExitRemote then
        pcall(ElevatorExitRemote.FireServer, ElevatorExitRemote)
        addLog("Portal", "Sent Elevator Exit remote & paused Auto-Join.")
        setStatus("Exited portal.", C.Sub)
    end
end))

local ZoneCard = createCard(PortalsPage, "Quick Zone Teleports (Direct CFrame)")
local ZoneRow = Instance.new("Frame")
ZoneRow.Size = UDim2.new(1, 0, 0, 28)
ZoneRow.BackgroundTransparency = 1
ZoneRow.Parent = ZoneCard

local ZoneLayout = Instance.new("UIListLayout")
ZoneLayout.FillDirection = Enum.FillDirection.Horizontal
ZoneLayout.Padding = UDim.new(0, 6)
ZoneLayout.Parent = ZoneRow

for _, z in ipairs({
    { Label = "Christmas Area", Fn = function()
        local xtp = workspace:FindFirstChild("Work") and workspace.Work:FindFirstChild("ChristmasTP")
        local xcf = ReplicatedStorage:GetAttribute("ChristmasLobbyCFrame")
        if xtp and xtp:IsA("BasePart") then
            teleportRootToPart(xtp)
            addLog("Portal", "Teleported to Christmas Area (ChristmasTP).")
        elseif typeof(xcf) == "CFrame" and LocalPlayer.Character and LocalPlayer.Character:FindFirstChild("HumanoidRootPart") then
            LocalPlayer.Character.HumanoidRootPart.CFrame = xcf
            addLog("Portal", "Teleported to ChristmasLobbyCFrame.")
        else
            addLog("Portal", "Christmas teleport destination not found.")
        end
    end },
    { Label = "Event / Military", Fn = function()
        local etp = workspace:FindFirstChild("Work") and workspace.Work:FindFirstChild("EventTP")
        if etp and etp:IsA("BasePart") then
            teleportRootToPart(etp)
            addLog("Portal", "Teleported via EventTP.")
        else
            addLog("Portal", "EventTP part not found.")
        end
    end },
    { Label = "Main Spawn", Fn = function()
        local sp = workspace:FindFirstChild("Lobby") and (workspace.Lobby:FindFirstChild("SpawnTP") or workspace.Lobby:FindFirstChildOfClass("SpawnLocation"))
        if sp and sp:IsA("BasePart") then
            teleportRootToPart(sp)
            addLog("Portal", "Teleported to Main Spawn.")
        end
    end },
}) do
    local b = Instance.new("TextButton")
    b.Size = UDim2.new(0.333, -4, 1, 0)
    b.BackgroundColor3 = C.Row
    b.Font = Enum.Font.GothamBold
    b.TextSize = 10
    b.TextColor3 = C.Text
    b.Text = z.Label
    b.Parent = ZoneRow
    addCorner(b, 5)
    addStroke(b, C.Stroke, 1)
    trackConn(b.MouseButton1Click:Connect(z.Fn))
end
end

-- ==================== TAB 4: LOGS & SYS ====================
local function buildLogsTab(LogsPage)
local SysCard = createCard(LogsPage, "ServerHop & System")

addCheckRow(SysCard, "Auto-Execute on ServerHop", initialLoaderCfg.autoExecute, function(state)
    local cfg = readLoaderSettings()
    cfg.autoExecute = state
    saveLoaderSettings(cfg)
    if state then
        armTeleportReloadIfEnabled()
        addLog("System", "Auto-Execute on ServerHop: ENABLED")
    else
        addLog("System", "Auto-Execute on ServerHop: DISABLED (shared with InGame)")
    end
end, C.Accent)

addSliderRow(SysCard, "Startup Load Delay (Loader / Hub)", 6, 60, initialLoaderCfg.loadDelaySec, function(v)
    return tostring(math.floor(v)) .. "s"
end, function(v)
    local cfg = readLoaderSettings()
    cfg.loadDelaySec = v
    saveLoaderSettings(cfg)
    addLog("System", "Startup load delay -> " .. tostring(v) .. "s (shared)")
end)

addCheckRow(SysCard, "Anti-AFK (No Idle Kick)", Config.AntiAFK, function(state)
    Config.AntiAFK = state
    saveLobbyConfig()
end, C.Green)

local LogCard = createCard(LogsPage, "Detailed Lobby Logs (Copyable)")

local LogScroll = Instance.new("ScrollingFrame")
LogScroll.Size = UDim2.new(1, 0, 0, 230)
LogScroll.BackgroundColor3 = C.Bg
LogScroll.BorderSizePixel = 0
LogScroll.ScrollBarThickness = 4
LogScroll.ScrollBarImageColor3 = C.Stroke
LogScroll.CanvasSize = UDim2.fromOffset(0, 0)
LogScroll.AutomaticCanvasSize = Enum.AutomaticSize.Y
LogScroll.Parent = LogCard
addCorner(LogScroll, 6)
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
LogBtnRow.Size = UDim2.new(1, 0, 0, 28)
LogBtnRow.BackgroundTransparency = 1
LogBtnRow.Parent = LogCard

local CopyLogsBtn = Instance.new("TextButton")
CopyLogsBtn.Size = UDim2.new(0.5, -3, 1, 0)
CopyLogsBtn.BackgroundColor3 = Color3.fromRGB(30, 58, 108)
CopyLogsBtn.Font = Enum.Font.GothamBold
CopyLogsBtn.TextSize = 11
CopyLogsBtn.TextColor3 = Color3.new(1, 1, 1)
CopyLogsBtn.Text = "Copy All Logs"
CopyLogsBtn.Parent = LogBtnRow
addCorner(CopyLogsBtn, 5)
addStroke(CopyLogsBtn, C.Accent, 1)

local ClearLogsBtn = Instance.new("TextButton")
ClearLogsBtn.Size = UDim2.new(0.5, -3, 1, 0)
ClearLogsBtn.Position = UDim2.new(0.5, 3, 0, 0)
ClearLogsBtn.BackgroundColor3 = C.Row
ClearLogsBtn.Font = Enum.Font.GothamBold
ClearLogsBtn.TextSize = 11
ClearLogsBtn.TextColor3 = C.Sub
ClearLogsBtn.Text = "Clear Logs"
ClearLogsBtn.Parent = LogBtnRow
addCorner(ClearLogsBtn, 5)
addStroke(ClearLogsBtn, C.Stroke, 1)

trackConn(CopyLogsBtn.MouseButton1Click:Connect(function()
    local fullText = table.concat(Hub.Logs, "\n")
    if fullText == "" then
        setStatus("Log is empty.", C.Sub)
        return
    end
    if copyTextToClipboard(fullText) then
        setStatus("Copied " .. tostring(#Hub.Logs) .. " log lines to clipboard!", C.Green)
    else
        setStatus("Clipboard API unavailable in this executor.", C.Amber)
    end
end))

trackConn(ClearLogsBtn.MouseButton1Click:Connect(function()
    table.clear(Hub.Logs)
    uiRefreshLogs()
    setStatus("Cleared logs.", C.Sub)
end))

uiRefreshLogs = function()
    if not isAlive() then
        return
    end
    LogBox.Text = table.concat(Hub.Logs, "\n")
end
end

buildWindow()
buildSummonTab(UI.Pages.Summon)
buildMailTab(UI.Pages.Mail)
buildPortalsTab(UI.Pages.Portals)
buildLogsTab(UI.Pages.Logs)

-- Display Refresh
uiRefreshDisplay = function()
    if not isAlive() then
        return
    end
    local data = getPlayerData()
    local limits = getMailLimits()
    if data then
        UI.BalanceLabel.Text = string.format(
            "Tokens: %s  |  Medals: %s  |  Cookies: %s",
            formatNumber(data.Tokens),
            formatNumber(data.Medals),
            formatNumber(data.Cookies)
        )
        local curPity, maxPity = getPityInfo(Config.Banner, data)
        UI.PityLabel.Text = string.format("Secret Pity (%s): %d / %d", Config.Banner, curPity, maxPity)

        local ad = type(data.AutoDelete) == "table" and data.AutoDelete or {}
        for rarityName, renderFn in pairs(UI.deleteControls) do
            renderFn(ad[rarityName] == true)
        end

        local wins = tonumber(data.Wins) or 0
        local cdLeft = math.max(0, math.ceil((Hub.LastMailSentAt or 0) + limits.SendCooldown - os.clock()))
        if Hub.LastMailSentAt == 0 then
            cdLeft = 0
        end
        if wins >= limits.MinWins then
            UI.MailReqLabel.Text = string.format("Wins: %d/%d (Unlocked) • Cooldown: %s", wins, limits.MinWins, cdLeft > 0 and (cdLeft .. "s") or "Ready")
            UI.MailReqLabel.TextColor3 = cdLeft > 0 and C.Amber or C.Green
        else
            UI.MailReqLabel.Text = string.format("Wins: %d/%d (Need %d more wins to gift!)", wins, limits.MinWins, limits.MinWins - wins)
            UI.MailReqLabel.TextColor3 = C.Red
        end
    end

    local inPortal, portalAmt = getElevatorGuiState()
    Hub.InPortal = inPortal
    if inPortal then
        UI.PortalStateLabel.Text = "Portal Status: INSIDE (" .. tostring(portalAmt ~= "" and portalAmt or "queued") .. ")"
        UI.PortalStateLabel.TextColor3 = C.Green
    else
        local emptyList = collectEmptyPortals(Config.PortalGroup, Config.PortalSize)
        UI.PortalStateLabel.Text = string.format("Portal Status: Lobby (%d empty '%s' matches)", #emptyList, Config.PortalGroup)
        UI.PortalStateLabel.TextColor3 = #emptyList > 0 and C.Sub or C.Amber
    end

    UI.DropSummaryLabel.Text = string.format(
        "Session: %d pulled (%d Top) | Last: %s",
        Hub.Stats.Hatched,
        Hub.Stats.Secrets,
        Hub.Stats.LastDrop
    )
    UI.MiniPill.Text = Config.AutoSummon
        and ("FNTD Summon • " .. Config.Banner .. " (" .. tostring(Hub.Stats.Hatched) .. ")")
        or (Config.AutoJoinPortal and ("FNTD Portal • " .. Config.PortalGroup) or "FNTD Lobby • Idle")
end
end

initUI()

-- Unload Cleanup
function Hub:Unload(opts)
    if not self.Alive then
        return
    end
    self.Alive = false
    local fromReload = (type(opts) == "table" and opts.fromReload == true)

    for _, conn in ipairs(self.Connections) do
        pcall(function()
            conn:Disconnect()
        end)
    end
    table.clear(self.Connections)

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

    if ENV.FNTD_Lobby == self then
        ENV.FNTD_Lobby = nil
    end
end

trackConn(UI.UnloadBtn.MouseButton1Click:Connect(function()
    Hub:Unload({ fromReload = false })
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

-- Live Update Hooks
if PlayerDataRemotes then
    for _, remoteName in ipairs({ "UpdateData", "UpdateStats" }) do
        local rem = PlayerDataRemotes:FindFirstChild(remoteName)
        if rem and rem:IsA("RemoteEvent") then
            trackConn(rem.OnClientEvent:Connect(function()
                if isAlive() then
                    uiRefreshDisplay()
                end
            end))
        end
    end
end
if AutoDeleteRemote and AutoDeleteRemote:IsA("RemoteEvent") then
    trackConn(AutoDeleteRemote.OnClientEvent:Connect(function()
        if isAlive() then
            uiRefreshDisplay()
        end
    end))
end
local function bindLobbyRemotes()
    if MailInboxUpdatedRemote and MailInboxUpdatedRemote:IsA("RemoteEvent") and not Hub.BoundRemotes[MailInboxUpdatedRemote] then
        Hub.BoundRemotes[MailInboxUpdatedRemote] = true
        trackConn(MailInboxUpdatedRemote.OnClientEvent:Connect(function()
            if isAlive() then
                addLog("Mail", "Server notified: Inbox updated.")
            end
        end))
    end
    if ElevatorCountRemote and ElevatorCountRemote:IsA("RemoteEvent") and not Hub.BoundRemotes[ElevatorCountRemote] then
        Hub.BoundRemotes[ElevatorCountRemote] = true
        trackConn(ElevatorCountRemote.OnClientEvent:Connect(function(cur, cap)
            if isAlive() then
                addLog("Portal", string.format("Elevator occupancy: %s/%s", tostring(cur), tostring(cap)))
                if tonumber(cur) and tonumber(cur) > 1 and Config.AutoJoinPortal and Config.PortalSize == "Solo (1P)" and ElevatorExitRemote then
                    pcall(ElevatorExitRemote.FireServer, ElevatorExitRemote)
                    addLog("Portal", "Auto-exited portal because count exceeded 1 for Solo mode.")
                end
            end
        end))
    end
end

bindLobbyRemotes()

-- Background UI Refresh Loop (0.8s)
spawnTracked(function()
    local mailPopulated = (#Hub.MailEntries > 0)
    while isAlive() do
        pcall(function()
            resolveLobbyDeps(0)
            bindLobbyRemotes()
            uiRefreshDisplay()
            if not mailPopulated and getPlayerData() then
                mailPopulated = true
                uiRefreshMailList()
                uiRefreshMailSelected()
            end
        end)
        task.wait(0.8)
    end
end)

-- Auto-Summon Worker Loop
spawnTracked(function()
    task.wait(0.6)
    while isAlive() do
        if Config.AutoSummon then
            local okCall, ok, msg = pcall(UI.performSummon, nil)
            if okCall then
                uiRefreshDisplay()
                if ok then
                    setStatus(msg, C.Green)
                    task.wait(Config.DelaySec)
                else
                    setStatus("Waiting: " .. tostring(msg), C.Amber)
                    task.wait(1.5)
                end
            else
                task.wait(1.5)
            end
        else
            task.wait(0.35)
        end
    end
end)

-- Auto-Join Empty Portal Worker Loop
spawnTracked(function()
    task.wait(1.0)
    while isAlive() do
        if Config.AutoJoinPortal then
            resolveLobbyDeps(0)
            local inNow = getElevatorGuiState()
            if not inNow then
                local okCall, ok, msg = pcall(tryEnterEmptyPortalOnce)
                if okCall then
                    setStatus(msg, ok and C.Green or C.Amber)
                    task.wait(ok and 2.5 or 2.0)
                else
                    task.wait(2.0)
                end
            else
                if Config.AutoStartElevator and ElevatorStartRemote and (os.clock() - (Hub.LastAutoStartAt or 0)) >= 3.0 then
                    Hub.LastAutoStartAt = os.clock()
                    pcall(ElevatorStartRemote.FireServer, ElevatorStartRemote)
                end
                task.wait(1.2)
            end
        else
            task.wait(0.5)
        end
    end
end)

-- Initialize Mail list & Recipient verification if saved
uiRefreshMailList()
uiRefreshMailSelected()
if Config.MailRecipient ~= "" then
    spawnTracked(function()
        local ok, res = lookupRecipient(Config.MailRecipient)
        if ok and type(res) == "table" then
            UI.RecipientBox.Text = res.Name
            UI.ResolvedLabel.Text = string.format("Verified: %s (ID: %s)", res.Name, tostring(res.UserId))
            UI.ResolvedLabel.TextColor3 = C.Green
        end
    end)
end

uiRefreshDisplay()
addLog("System", "Lobby Hub initialized (PlaceId: " .. tostring(game.PlaceId) .. ").")
setStatus("Lobby Hub Ready.", C.Green)
pcall(function()
    StarterGui:SetCore("SendNotification", {
        Title = "FNTD Lobby Hub",
        Text = "Ready (Summon, Mail, Portals, Logs).",
        Duration = 3,
    })
end)
