-- autobuy.lua : GUI autobuyer for plaza booths with a saved "Auto Buy Items" list.
-- Buys through the game's own BoothController.PurchaseListing (confirmed working by the user).
-- v3: dark glass UI (near-black navy, red accent, lavender highlights), smooth animations.
-- v4: bulk select (checkboxes + one price/qty for all ticked items), random hops with a
--     7 minute per-server lockout, and a Config tab to export / import the queue and hop settings as one code.

local Config = {
    -- from the user's roblox:// link and booth_data.txt
    PlaceId = 16581637217,
    SeedVisitedJobIds = {
        "6b1a6b26-f90c-4020-95ef-de8d36376d93",
        "ca4c3cd9-eae3-4120-8c92-daec7df12a69",
    },

    BuyTypes = { Sword = true, Emote = true, Explosion = true }, -- Explosion: listing Type assumed from ItemInfo.ItemType, check the Log tab

    ScanInterval = 2,     -- seconds between scans while running
    -- turbo hopping: shorter waits, and leave as soon as the booths have settled with nothing to buy
    TurboSettleSeconds = 1,
    TurboGraceSeconds = 0.5,
    TurboScanInterval = 1,
    TurboMinSeconds = 3,      -- never leave sooner than this after the game is ready
    TurboStableSeconds = 2,   -- the listing count must be unchanged this long
    StaySeconds = 8,      -- default seconds in one server before hopping when nothing was bought
    MaxTriesPerScan = 3,  -- buy attempts per scan
    SettleSeconds = 4,
    ReadyGraceSeconds = 2,   -- after the game looks loaded, wait this long before the first buy
    LoadTimeoutSeconds = 45, -- a server that never finishes loading is left (when auto-hop is on)
    MaxBuyRetries = 4,       -- a failed buy on the same listing is retried this many times before it is skipped
    ReplionTimeout = 8,

    -- hopping
    HopStart = 30,                -- biggest server size a random hop may pick
    HopFloor = 1,                 -- smallest server size a random hop may pick
    ServerListPages = 5,          -- pages of 100 servers fetched per list refresh
    ServerCacheSeconds = 600,     -- reuse a server list this long, also across hops
    ServerStaleSeconds = 1800,     -- an older list is still usable this long when Roblox rate limits us
    RateLimitSeconds = 120,        -- after a 429, send no server list request for this long
    EnoughCandidates = 200,       -- stop paging once this many joinable servers at or below HopStart are known
    ServerFile = "autobuy_servers.json",
    VisitedTtlSeconds = 420,      -- 7 minutes: a server we were in is never picked again before this has passed (counted from leaving it)
    AttemptCooldownSeconds = 120, -- a server we tried (and failed to join) is skipped this long
    TeleportTimeoutSeconds = 25,  -- no arrival and no failure event after this long = treat as failed
    MaxHopAttempts = 5,           -- tries per hop round before giving up until the next scan

    ToggleKey = Enum.KeyCode.RightShift, -- show / hide the window
    MaxLogLines = 150,

    VisitedFile = "autobuy_visited.json",
    SettingsFile = "autobuy_settings.json",
    LogFile = "autobuy_log.txt",
    ScriptFile = "autobuy.lua",
    ExportFile = "autobuy_config_share.txt",  -- "Save to file" in the Config tab writes here
    ImportFile = "autobuy_config_import.txt", -- "Load code from file" in the Config tab reads this
    TierField = "tier",   -- ItemLoader sword info field, read from the user's FIELDS log (trace-9)
    RapHistoryFile = "autobuy_rap.json",
    RapAlertWindowSeconds = 3600, -- a move is "sudden" when it happens within this long of the last reference value
    RapHoldSeconds = 21600,       -- a protected item stays held this long unless its RAP comes back down
    MaxBulk = 300,        -- most items that can be ticked at once
    QueuePageSize = 50,   -- queue cards drawn per page
    MaxQueueItems = 3000, -- queue size limit, also applied to imported configs
}

local Players = game:GetService("Players")
local TeleportService = game:GetService("TeleportService")
local HttpService = game:GetService("HttpService")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local StarterGui = game:GetService("StarterGui")
local UserInputService = game:GetService("UserInputService")
local TweenService = game:GetService("TweenService")

local env = (getgenv and getgenv()) or _G

-- Autoexec and queue_on_teleport can both start this script on the same join. Only the first copy may boot.
-- Must stay above every yield. A manual re-run is allowed again after DuplicateWindowSeconds.
local DuplicateWindowSeconds = 60
if env.WrenchAutoBuyBoot and env.WrenchAutoBuyBoot.job == game.JobId
    and os.time() - env.WrenchAutoBuyBoot.at < DuplicateWindowSeconds then
    print("[autobuy] already starting or running in this server, duplicate copy exits")
    return
end
env.WrenchAutoBuyBoot = { job = game.JobId, at = os.time() }

-- Each account keeps its own saves, so accounts sharing one executor folder do not overwrite each other.
-- The server list and RAP history stay shared. A first run copies the old single-account files over.
while not Players.LocalPlayer do task.wait() end
for _, field in ipairs({ "SettingsFile", "VisitedFile", "LogFile" }) do
    local shared = Config[field]
    local own = shared:gsub("(%.%w+)$", "_" .. tostring(Players.LocalPlayer.UserId) .. "%1")
    if isfile and readfile and writefile and not isfile(own) and isfile(shared) then
        pcall(function() writefile(own, readfile(shared)) end)
    end
    Config[field] = own
end
local runId = tostring(os.clock()) .. "-" .. tostring(math.random(1, 1000000))
local alive = true
local function current() return alive and env.WrenchAutoBuyRun == runId end

local conns = {}
local toastFn -- assigned once the GUI exists

-- Logging and status -----------------------------------------------------------

local logLines, logCounter = {}, 0
local onLogLine -- assigned once the GUI exists

local function log(...)
    local parts = table.pack(...)
    for i = 1, parts.n do parts[i] = tostring(parts[i]) end
    local text = table.concat(parts, " ")
    local line = "[autobuy] " .. text
    print(line)
    logCounter += 1
    local entry = { n = logCounter, time = os.date("%H:%M:%S"), text = text }
    logLines[#logLines + 1] = entry
    if #logLines > Config.MaxLogLines then table.remove(logLines, 1) end
    if onLogLine then pcall(onLogLine, entry) end
    if writefile and appendfile then
        if isfile and not isfile(Config.LogFile) then pcall(writefile, Config.LogFile, "") end
        pcall(appendfile, Config.LogFile, line .. "\n")
    end
end

local function notify(text, kind)
    pcall(function()
        StarterGui:SetCore("SendNotification", { Title = "autobuy", Text = text, Duration = 6 })
    end)
    if toastFn then pcall(toastFn, text, kind) end
end

local statusLabel
local lastStatus = ""
local function setStatus(text)
    if text == lastStatus then return end
    lastStatus = text
    if statusLabel then statusLabel.Text = text end
    log(text)
end

-- Settings (everything saved, survives hops, rejoins and closing the window) ------

local S = {
    filterType = "Sword",
    selItem = nil, selType = nil,   -- current pick in the item list
    priceText = "", countText = "1", rapText = "",
    items = {},                     -- Auto Buy Items: { type, name, maxPrice, count, remaining }
    autoHop = true,
    turbo = true, theme = "Cat Cafe",
    running = false,
    autoRun = false, autoRunPath = nil,
    closed = false,
    winPos = nil,                   -- { x = , y = } offsets from screen center
    tab = "Browse",
    hopStart = Config.HopStart,
    hopFloor = Config.HopFloor,
    staySeconds = Config.StaySeconds,
    settingsVersion = 3,            -- v2 reset the saved stay time to 2 s; v3 replaced "preferred size" by hopStart / hopFloor
    listedOnly = true,              -- Browse shows only items listed in this server
    smallType = "Sword", smallMin = "100", smallMax = "1k",
    smallQty = "1",
    webhook = "",                  -- Discord webhook URL, entered on the Config tab
    botUrl = "", botKey = "",      -- bot.py address and shared key, entered on the Config tab
    dealsOn = true, dealMinPct = 0, -- under-RAP posts to the bot; 0 = anything below RAP
    overrides = {},                -- "Type|name" -> value used instead of RAP for percent limits and deals
    tiers = {},                    -- "Type|tier" -> { on = bool, pct = "50" }
    bands = {                      -- RAP price bands for Smalls: first matching row wins
        { min = "100", max = "500", pct = "50" }, { min = "500", max = "1k", pct = "25" },
        { min = "", max = "", pct = "" }, { min = "", max = "", pct = "" },
    },
    snipe = false,                 -- hop and post deals to the bot, never buy
    dealTypes = {},                -- "Sword" -> false hides that type from bot posts
    dealMaxPrice = 0,              -- 0 = no price cap on bot posts
    statDeals = 0, statHops = 0,
    muted = {},                    -- "Type|name" -> true: no alerts, and Smalls never adds it
    rarityField = "",              -- ItemLoader info field that holds rarity; unknown until read from the game
    rarityRules = "default=20",    -- percent under RAP per rarity value
    alertPct = 20,                  -- RAP move (percent) that raises an alert, 0 = off
    protectPct = 25,                -- RAP rise (percent) that makes percent buys use the old RAP, 0 = off
}

local TABS = { "Browse", "Queue", "Smalls", "Booth", "Discord", "Alerts", "Server", "Themes", "Config", "Log" }
-- two rows of navigation: a section on top, its pages underneath
local NAV = {
    { name = "Treats", pages = { "Browse", "Queue", "Smalls" } },
    { name = "Prowl", pages = { "Booth", "Discord", "Alerts" } },
    { name = "Den", pages = { "Server", "Themes", "Config", "Log" } },
    labels = { Browse = "Items", Smalls = "Auto add", Discord = "Snipe & bot", Config = "Backup" },
}

local settingsLocked = false -- true when a settings file exists but cannot be read: never overwrite it

-- Rules pushed by the Discord bot with every sync (!rule !ignore !cap !floor !rejoin !watch)
local Rules = {}
function Rules.byName(map, name, shown)
    return map[string.lower(name)] or (shown and map[string.lower(shown)])
end
function Rules.ignored(seller)
    return seller ~= nil and table.find(S.ignoreSellers or {}, string.lower(seller)) ~= nil
end
function Rules.watched(name, shown)
    local a, b = string.lower(name), string.lower(shown or name)
    for _, w in ipairs(S.watchList or {}) do
        if string.find(a, w, 1, true) or string.find(b, w, 1, true) then return true end
    end
    return false
end
function Rules.spentToday()
    if S.spentDay ~= os.date("!%Y%m%d") then S.spentDay, S.spent = os.date("!%Y%m%d"), 0 end
    return S.spent
end
-- why this purchase is not allowed, or nil
function Rules.blocked(price, tokens)
    local floor, cap = S.tokenFloor or 0, S.dailyCap or 0
    if floor > 0 and tokens and tokens - price < floor then return "Token floor" end
    if cap > 0 and Rules.spentToday() + price > cap then return "daily cap" end
    return nil
end
-- returns true when something changed
function Rules.apply(c)
    if type(c) ~= "table" then return false end
    local rules, ignore, watch = {}, {}, {}
    for k, v in pairs(type(c.rules) == "table" and c.rules or {}) do
        if type(k) == "string" and type(v) == "number" and v > 0 and v < 100 then rules[k] = v end
    end
    for _, v in ipairs(type(c.ignore) == "table" and c.ignore or {}) do
        if type(v) == "string" then ignore[#ignore + 1] = v end
    end
    for _, v in ipairs(type(c.watch) == "table" and c.watch or {}) do
        if type(v) == "string" and #v >= 3 then watch[#watch + 1] = v end
    end
    local cap, floor, rejoin = tonumber(c.cap) or 0, tonumber(c.floor) or 0, c.rejoin == true
    local function sig(r, i, w, a, b, d)
        local keys = {}
        for k, v in pairs(r) do keys[#keys + 1] = k .. "=" .. v end
        table.sort(keys)
        return table.concat(keys, ";") .. "|" .. table.concat(i, ";") .. "|" .. table.concat(w, ";") .. "|" .. a .. "|" .. b .. "|" .. tostring(d)
    end
    local changed = sig(rules, ignore, watch, cap, floor, rejoin)
        ~= sig(S.itemRules or {}, S.ignoreSellers or {}, S.watchList or {}, S.dailyCap or 0, S.tokenFloor or 0, S.autoRejoin == true)
    S.itemRules, S.ignoreSellers, S.watchList, S.dailyCap, S.tokenFloor, S.autoRejoin = rules, ignore, watch, cap, floor, rejoin
    return changed
end

local function saveSettings()
    if not current() or settingsLocked or not writefile then return end
    local ok, data = pcall(HttpService.JSONEncode, HttpService, S)
    if not ok then log("settings not saved:", tostring(data)) return end
    -- two copies: a write cut off by a teleport can damage at most one of them
    pcall(writefile, Config.SettingsFile, data)
    pcall(writefile, Config.SettingsFile .. ".bak", data)
end

-- returns the decoded table (or nil), and whether any settings file was seen
local function readSettings()
    local seen = false
    for _, path in ipairs({ Config.SettingsFile, Config.SettingsFile .. ".bak" }) do
        if isfile(path) then
            seen = true
            local ok, d = pcall(function() return HttpService:JSONDecode(readfile(path)) end)
            if ok and type(d) == "table" then return d, true end
        end
    end
    return nil, seen
end

-- Discord webhook: one-way messages, sent from their own thread. The URL is a secret: it is never
-- logged and is not part of the share code.
local Discord = { queue = {}, busy = false }
local discordRequest = request or http_request or (syn and syn.request) or (http and http.request)

-- pure: true only for a Discord webhook address
function Discord.valid(url)
    if type(url) ~= "string" then return false end
    local host, path = url:match("^https://([%w%.]+)(/api/webhooks/%d+/[%w_%-]+)$")
    return path ~= nil and (host == "discord.com" or host == "discordapp.com"
        or host == "ptb.discord.com" or host == "canary.discord.com")
end

local function post(text)
    local body = HttpService:JSONEncode({ content = text:sub(1, 1900), allowed_mentions = { parse = {} } })
    for _ = 1, 3 do
        local ok, res = pcall(discordRequest, {
            Url = S.webhook, Method = "POST", Headers = { ["Content-Type"] = "application/json" }, Body = body,
        })
        if not ok or type(res) ~= "table" then return false, "no response" end
        if res.StatusCode == 200 or res.StatusCode == 204 then return true end
        if res.StatusCode ~= 429 then return false, "HTTP " .. tostring(res.StatusCode) end
        local dOk, data = pcall(HttpService.JSONDecode, HttpService, res.Body)
        task.wait(math.clamp(dOk and type(data) == "table" and tonumber(data.retry_after) or 5, 1, 30))
    end
    return false, "rate limited"
end

function Discord.send(text)
    if not discordRequest or not Discord.valid(S.webhook) or #Discord.queue >= 30 then return false end
    Discord.queue[#Discord.queue + 1] = text
    if not Discord.busy then
        Discord.busy = true
        task.spawn(function()
            while #Discord.queue > 0 do
                local ok, sent, why = pcall(post, table.remove(Discord.queue, 1))
                if not ok or not sent then log("Discord message failed:", ok and why or "internal error") end
                if #Discord.queue > 0 then task.wait(2) end
            end
            Discord.busy = false
        end)
    end
    return true
end

-- give pending messages a moment before a teleport destroys this script
function Discord.flush(timeout)
    local t0 = os.clock()
    while Discord.busy and os.clock() - t0 < timeout do task.wait(0.1) end
end

local function validPos(p)
    return type(p) == "table" and type(p.x) == "number" and type(p.y) == "number"
        and math.abs(p.x) < 5000 and math.abs(p.y) < 5000
end

local function loadSettings()
    if not (isfile and readfile) then return end
    local d, seen
    for _ = 1, 5 do
        d, seen = readSettings()
        if d then break end
        task.wait(0.5) -- autoexec can run very early, give the file another chance
    end
    if not d then
        if seen then
            settingsLocked = true
            log("WARNING: settings file is unreadable, leaving it untouched. Nothing will be saved this session.")
        end
        return
    end
    if type(d.filterType) == "string" and Config.BuyTypes[d.filterType] then S.filterType = d.filterType end
    if type(d.selItem) == "string" and type(d.selType) == "string" then S.selItem, S.selType = d.selItem, d.selType end
    if type(d.priceText) == "string" then S.priceText = d.priceText end
    if type(d.countText) == "string" then S.countText = d.countText end
    if type(d.autoHop) == "boolean" then S.autoHop = d.autoHop end
    if type(d.running) == "boolean" then S.running = d.running end
    if type(d.autoRun) == "boolean" then S.autoRun = d.autoRun end
    if type(d.autoRunPath) == "string" then S.autoRunPath = d.autoRunPath end
    if type(d.closed) == "boolean" then S.closed = d.closed end
    if validPos(d.winPos) then S.winPos = { x = d.winPos.x, y = d.winPos.y } end
    if table.find(TABS, d.tab) then S.tab = d.tab end
    if type(d.listedOnly) == "boolean" then S.listedOnly = d.listedOnly end
    if type(d.smallType) == "string" and Config.BuyTypes[d.smallType] then S.smallType = d.smallType end
    if type(d.smallMin) == "string" then S.smallMin = d.smallMin end
    if type(d.smallMax) == "string" then S.smallMax = d.smallMax end
    if type(d.smallQty) == "string" then S.smallQty = d.smallQty end
    if type(d.webhook) == "string" then S.webhook = d.webhook end
    if type(d.botUrl) == "string" then S.botUrl = d.botUrl end
    if type(d.botKey) == "string" then S.botKey = d.botKey end
    if type(d.dealsOn) == "boolean" then S.dealsOn = d.dealsOn end
    if type(d.dealMinPct) == "number" and d.dealMinPct >= 0 and d.dealMinPct < 100 then S.dealMinPct = d.dealMinPct end
    if type(d.overrides) == "table" then
        for key, v in pairs(d.overrides) do
            if type(key) == "string" and type(v) == "number" and v > 0 and v < math.huge then S.overrides[key] = v end
        end
    end
    if type(d.tiers) == "table" then
        for key, c in pairs(d.tiers) do
            if type(key) == "string" and type(c) == "table" and type(c.pct) == "string" then
                S.tiers[key] = { on = c.on == true, pct = c.pct }
            end
        end
    end
    if type(d.bands) == "table" then
        for i = 1, #S.bands do
            local b = d.bands[i]
            if type(b) == "table" and type(b.min) == "string" and type(b.max) == "string" and type(b.pct) == "string" then
                S.bands[i] = { min = b.min, max = b.max, pct = b.pct }
            end
        end
    end
    if type(d.snipe) == "boolean" then S.snipe = d.snipe end
    if type(d.turbo) == "boolean" then S.turbo = d.turbo end
    if type(d.theme) == "string" then S.theme = d.theme end
    Rules.apply({ rules = d.itemRules, ignore = d.ignoreSellers, watch = d.watchList, cap = d.dailyCap,
        floor = d.tokenFloor, rejoin = d.autoRejoin })
    if type(d.spentDay) == "string" and type(d.spent) == "number" then S.spentDay, S.spent = d.spentDay, d.spent end
    if type(d.dealTypes) == "table" then
        for typ, v in pairs(d.dealTypes) do
            if Config.BuyTypes[typ] and v == false then S.dealTypes[typ] = false end
        end
    end
    for _, k in ipairs({ "dealMaxPrice", "statDeals", "statHops" }) do
        if type(d[k]) == "number" and d[k] >= 0 and d[k] < math.huge then S[k] = d[k] end
    end
    if type(d.muted) == "table" then
        for key, v in pairs(d.muted) do
            if type(key) == "string" and v == true then S.muted[key] = true end
        end
    end
    if type(d.rarityField) == "string" then S.rarityField = d.rarityField end
    if type(d.rarityRules) == "string" then S.rarityRules = d.rarityRules end
    if type(d.alertPct) == "number" and d.alertPct >= 0 and d.alertPct < 10000 then S.alertPct = d.alertPct end
    if type(d.protectPct) == "number" and d.protectPct >= 0 and d.protectPct < 10000 then S.protectPct = d.protectPct end
    if type(d.rapText) == "string" then S.rapText = d.rapText end
    -- v3 files only: the old "preferred size" (29) is not carried over into the new descending hop order
    if d.settingsVersion == 3 then
        if type(d.hopStart) == "number" and d.hopStart == d.hopStart then S.hopStart = math.clamp(math.floor(d.hopStart), 1, 100) end
        if type(d.hopFloor) == "number" and d.hopFloor == d.hopFloor then S.hopFloor = math.clamp(math.floor(d.hopFloor), 1, 100) end
    end
    if (d.settingsVersion == 2 or d.settingsVersion == 3) and type(d.staySeconds) == "number" and d.staySeconds == d.staySeconds then
        S.staySeconds = math.clamp(math.floor(d.staySeconds), 1, 600)
    end
    if type(d.items) == "table" then
        for _, e in ipairs(d.items) do
            if type(e) == "table" and type(e.type) == "string" and Config.BuyTypes[e.type]
                and type(e.name) == "string" and type(e.count) == "number" and e.count >= 1 then
                local price = (type(e.maxPrice) == "number" and e.maxPrice == e.maxPrice and e.maxPrice > 0) and e.maxPrice or nil
                local pct = (type(e.rapPct) == "number" and e.rapPct == e.rapPct and e.rapPct > 0 and e.rapPct < 100) and e.rapPct or nil
                local count = math.clamp(math.floor(e.count), 1, 999)
                local rem = type(e.remaining) == "number" and math.clamp(math.floor(e.remaining), 0, count) or count
                if price or pct then
                    S.items[#S.items + 1] = { type = e.type, name = e.name, maxPrice = price, rapPct = pct, count = count, remaining = rem }
                end
            end
        end
    end
end

-- Display names. Booth listings only carry the internal id (Emote256); the titles live in
-- ReplicatedStorage.Shared.EmoteIds.IdsToEmotes (id -> title), found by the user's scan.
local emoteTitles, emoteTitlesTried = nil, false
local function getEmoteTitles()
    if emoteTitles or emoteTitlesTried then return emoteTitles end
    emoteTitlesTried = true
    local ok, mod = pcall(function() return require(ReplicatedStorage.Shared.EmoteIds) end)
    if ok and type(mod) == "table" and type(mod.IdsToEmotes) == "table" then
        emoteTitles = mod.IdsToEmotes
    else
        log("EmoteIds.IdsToEmotes not reachable, showing raw emote ids")
    end
    return emoteTitles
end

local function displayName(typ, id)
    if typ == "Emote" then
        local titles = getEmoteTitles()
        local title = titles and titles[id]
        if type(title) == "string" and title ~= "" then return title end
    end
    return id
end

-- Full catalog of everything that can exist (not only what is listed right now).
-- Emotes: every entry of Shared.EmoteIds.IdsToEmotes (id -> title).
-- Swords: Common.ItemsUtil.ItemLoader.swords (key = sword name, same text the booth listing
-- carries in ItemName). Both sources confirmed by the user's scans.
local catalog
local catalogReady = {} -- item type -> true once its full catalog loaded
local CATALOG_CATEGORIES = { Sword = "swords", Explosion = "explosions" } -- ItemLoader category per type
local function getCatalog()
    if catalog then return catalog end
    catalog = {}
    local counts = { Emote = 0, Sword = 0, Explosion = 0 }
    local titles = getEmoteTitles()
    if titles then
        for id, title in pairs(titles) do
            if type(id) == "string" and type(title) == "string" and title ~= "" then
                catalog[#catalog + 1] = { type = "Emote", name = id, display = title }
                counts.Emote += 1
            end
        end
    end
    catalogReady.Emote = counts.Emote > 0
    local okI, loader = pcall(function() return require(ReplicatedStorage.Common.ItemsUtil.ItemLoader) end)
    for typ, cat in pairs(CATALOG_CATEGORIES) do
        local src = okI and type(loader) == "table" and loader[cat]
        if type(src) == "table" then
            for key, info in pairs(src) do
                if type(key) == "string" then
                    local display = (type(info) == "table" and type(info.name) == "string" and info.name ~= "") and info.name or key
                    catalog[#catalog + 1] = { type = typ, name = key, display = display }
                    counts[typ] += 1
                end
            end
        end
        catalogReady[typ] = counts[typ] > 0
        if not catalogReady[typ] then log(("ItemLoader.%s not reachable, %s list shows only listed items"):format(cat, typ)) end
    end
    log(("catalog built: %d emotes, %d swords, %d explosions"):format(counts.Emote, counts.Sword, counts.Explosion))
    return catalog
end
-- The game's RAP lookup can yield forever on some servers. It always runs on its own thread, so
-- callers get nil ("unknown") instead of freezing. The UI never waits; the buyer passes a timeout.
local Rap = { cache = {}, jobs = {}, stalledUntil = 0 }

-- RAP watch: keeps a reference value per item on disk and alerts when RAP moves sharply.
local RapWatch = { history = {}, dirty = false, savedAt = 0 }
if isfile and readfile and isfile(Config.RapHistoryFile) then
    local ok, d = pcall(function() return HttpService:JSONDecode(readfile(Config.RapHistoryFile)) end)
    if ok and type(d) == "table" then RapWatch.history = d end
end

-- pure: returns change in percent (nil = no alert) and the reference entry to keep
function RapWatch.judge(ref, value, now, pct, window)
    if type(ref) ~= "table" or type(ref.v) ~= "number" or type(ref.t) ~= "number" or ref.v <= 0
        or now - ref.t > window then
        return nil, { v = value, t = now }
    end
    local change = (value - ref.v) / ref.v * 100
    if pct > 0 and math.abs(change) >= pct then return change, { v = value, t = now } end
    return nil, ref
end

-- Hardcoded mutes from the user's list. Matched by item id or display name, case ignored.
-- These cannot be unmuted in game or from Discord: delete the line here instead.
local HardMutes, HardMuteNames = {}, {}
for line in ([[
Emote|Amber Edge Emote
Emote|Astral Enlightenment
Emote|Aurora Step
Emote|Celestial Awakening
Emote|Chrome Dial Lance
Emote|Cloud Summon
Emote|Cupid's Gift
Emote|Dark Embrace
Emote|Dark Prince
Emote|Eternal Clockwork
Emote|Event Horizon
Emote|Failed Firebender
Emote|Fire Breath
Emote|Gecko
Emote|Hot Cocoa
Emote|Ice Dance
Emote|Mythical Enchanter
Emote|NO BATIDÃO
Emote|Necrotic Ruler
Emote|Ocean Surfer
Emote|Phoenix's Rise
Emote|Polar Bear Emote
Emote|Ring Around a Rosy
Emote|Sea Turtle
Emote|Sinister Awakening
Emote|Skeleton Dance
Emote|Skeleton Juggle
Emote|Sword in Stone
Emote|Venom's Wrath
Emote|Weeping Angel
Emote|Wolf Greatsword
Emote|Zeus' Revenge
Explosion|2025 firework
Explosion|4th July
Explosion|Arctic Cataclysm
Explosion|Blizzard Smash
Explosion|Blue Hexplosion
Explosion|Captain's Curse
Explosion|Dragon Explosion
Explosion|Ethereal Collapse
Explosion|Fate's Fracture
Explosion|Galactic Annihilation
Explosion|Gecko's Taunt Explosion
Explosion|Giant Egg
Explosion|Hex Impact
Explosion|Icicle Burst
Explosion|Mythical Meltdown
Explosion|Paw Punch
Explosion|Periastron's Ending
Explosion|Purple Heart
Explosion|Ranked Season 21 Champion
Explosion|Royal Relic Crown
Explosion|Seafloor Fracture
Explosion|Serpent's Cataclysm
Sword|Aetherial Azure Reckoner
Sword|Allseeing Spear
Sword|Amethyst Greatsword
Sword|Ancient Iceblade
Sword|Arctic King's Blade
Sword|Astral Rupture
Sword|Autumn Sovereign
Sword|Awakened Cosmic Keystone
Sword|Awakened Ethereal Scythe
Sword|Awakened Kraken's Wraith
Sword|Awakened Subversion
Sword|Azure Seraph Blade
Sword|Azure Thunderbolt
Sword|Azurethorn Blade
Sword|Azurethorn Scythe
Sword|Blackhole Katana
Sword|Blade of Eras
Sword|Blade of the Fallen King
Sword|Blizzard Katana
Sword|Blizzard Slayer
Sword|Bloodfang Halberd
Sword|Bloom Shuriken
Sword|Bloomlight Greatscythe
Sword|Bunny's Edge
Sword|Candycane
Sword|Celestial Dawn Blade
Sword|Celestial Spear
Sword|Celestial Staff
Sword|Champion's Excalibur
Sword|Chaos Dagger
Sword|Chroma Pearlblade
Sword|Chromafire Blade
Sword|Chrono's Descent
Sword|Clockwork Blueblade
Sword|Corrupted Bow
Sword|Corrupted Staff
Sword|Crimson Fall
Sword|Crimson Katana
Sword|Crypt Keeper
Sword|Cursed Obsession
Sword|Cyber King's Sword
Sword|Cyber Slasher
Sword|Cybotic Greatsword
Sword|Demonic Blade
Sword|Desert Blade
Sword|Draconic Blade
Sword|Dragon Katana
Sword|Dragon Scythe
Sword|Dragon's Omen
Sword|Dual Chroma Blasters
Sword|Dual Cyber Sickle
Sword|Dual Cyborg Blade
Sword|Dual Demonic Greatsword
Sword|Dual Devil Katana
Sword|Dual Eclipse Gleam
Sword|Dual Fire Blasters
Sword|Dual Fire Katana
Sword|Dual Frosted Gleam
Sword|Dual Gold Vanity Blade
Sword|Dual Holo Fan
Sword|Dual Kitsune Blade
Sword|Dual Lightning Dagger
Sword|Dual Lucky Fan
Sword|Dual Neon Vipers
Sword|Dual Sakura Fan
Sword|Dual Star Staffs
Sword|Dual Summer Fans
Sword|Eclipse Reaper
Sword|Eclipse Slayer
Sword|Eclipse Warblade
Sword|Elemental Masterblade
Sword|Eternal Nightmare
Sword|Eternal Staff
Sword|Everbloom Fang
Sword|Evil Runics Blade
Sword|Fallen Cherub's Blade
Sword|Firebloom Blade
Sword|Flamingo Slayer
Sword|Flowing Fists
Sword|Flutter Blade
Sword|Fortune Seeker
Sword|Frostbane
Sword|Frosted Gleam
Sword|Galactic Halberd
Sword|Ghost Slicer
Sword|Ghostfish Blade
Sword|Gilded Harvest
Sword|Glacial Blade
Sword|Glacial Crown
Sword|Golden Slicer
Sword|Grass Blade
Sword|Guardian Spear
Sword|Hallow's Edge
Sword|Headless Horror
Sword|Heart Blade
Sword|Hero of Hope Saber
Sword|Hibiscus Blade
Sword|Holy Blade
Sword|Horizon Reaper
Sword|Ice King's Bow
Sword|Ice Warrior
Sword|Inferno Reaver
Sword|Ironrose Blade
Sword|Jade Blade
Sword|Katana of Hearts
Sword|Keyblade
Sword|Kraken Blade
Sword|Laser Twinblade
Sword|Liberty Blade
Sword|Lightning Sickle
Sword|Loveclaw Blade
Sword|Lover's Axe
Sword|Lumina Spear
Sword|Lyra's Relicblade
Sword|Monarch Blade
Sword|Moon Cycle Saber
Sword|Moonlight Blade
Sword|Mortal's Demise
Sword|Nature Cards
Sword|Nebula Katana
Sword|Nebula Warrior
Sword|New Year's Lance
Sword|New Year's Sickles
Sword|New Year's Spear
Sword|New Years Greatsword
Sword|New Years Slicer
Sword|Nightfall
Sword|Northern Fury
Sword|Nyxpetal Blade
Sword|Ocean's Fury
Sword|Oceanic Captain
Sword|Oniwake
Sword|Pearl Shard
Sword|Plasma Blaster
Sword|Plasma Blasters
Sword|Play Sword
Sword|Prince Legacy Blade
Sword|Princess Katana
Sword|Prismatic Gem Blade
Sword|Prismatic Katana
Sword|Pumpkin Reaper
Sword|Ranked NA Season 2 Top 100 Sword
Sword|Ranked NA Season 2 Top 25 Sword
Sword|Ranked Season 1 Top 200 Sword
Sword|Ranked Season 1 Top 50 Sword
Sword|Ranked Season 10 Top 50
Sword|Ranked Season 11 Champion
Sword|Ranked Season 11 Top 200
Sword|Ranked Season 12 Champion
Sword|Ranked Season 16 Top 50
Sword|Ranked Season 18 Top 50
Sword|Ranked Season 19 Top 50
Sword|Ranked Season 2 Top 50 Sword
Sword|Ranked Season 20 Champion
Sword|Ranked Season 20 Top 50
Sword|Ranked Season 3 Top 50 Sword
Sword|Ranked Season 4 Top 100 Sword
Sword|Ranked Season 4 Top 25 Sword
Sword|Ranked Season 6 Champion
Sword|Ranked Season 6 Top 50
Sword|Ranked Season 8 Champion
Sword|Ranked Season 8 Top 200
Sword|Ranked Season 8 Top 50
Sword|Ranked Season 9 Champion
Sword|Ranked Season 9 Top 200
Sword|Ranked Season 9 Top 50
Sword|Raven Greatsword
Sword|Reborn Wings Blade
Sword|Relic Scythe
Sword|Resolution Blade
Sword|Resurrection Blade
Sword|Resurrection Scythe
Sword|Revenant's Vow
Sword|Riftflare Blade
Sword|River Dragon Blade
Sword|Rose Blade
Sword|Rose Piercer
Sword|Rose Railgun
Sword|Runic Dragonslayer
Sword|SPARKLERR
Sword|Sakura Katana
Sword|Savior Greatsword
Sword|Sentinel Blade
Sword|Shadow Monarch Blade
Sword|Shadowed Cutter
Sword|Shatterflight Bird
Sword|Silent Skies
Sword|Snowball Cleaver
Sword|Snowveil Blade
Sword|Soulbloom Scissors
Sword|Spring Runicblade
Sword|Spring Saber
Sword|Spring Sun Bow
Sword|Stellar Revolver
Sword|Storm Slicer
Sword|Super Quantum
Sword|Tidewither
Sword|Titanbreaker Zweilhander
Sword|Twilight Bite
Sword|Valor's Rage
Sword|Vampire Saw
Sword|Vaporwave Blade
Sword|Velvet Blade
Sword|Verdant Thorn Blade
Sword|Voided Greatscythe
Sword|Voidling Sword
Sword|Voidstrike Blade
Sword|Volcanic Axe
Sword|Water Bow
Sword|Whitefire Blade
Sword|Wildheart
Sword|Wintery Greatblade
Sword|Yin Yang Katana
Sword|Yin Yang Scythe
Sword|Yuleflame
]]):gmatch("[^\r\n]+") do
    HardMutes[line:lower()] = true
    HardMuteNames[#HardMuteNames + 1] = line
end

local function isHardMuted(typ, name)
    return HardMutes[(typ .. "|" .. name):lower()] == true
        or HardMutes[(typ .. "|" .. tostring(displayName(typ, name))):lower()] == true
end

local function isMuted(typ, name)
    return S.muted[typ .. "|" .. name] == true or isHardMuted(typ, name)
end

local Alerts = { changed = true }

function Alerts.add(typ, name, from, to, held)
    RapWatch.history["alert|" .. typ .. "|" .. name] = { type = typ, name = name, from = from, to = to, held = held, at = os.time() }
    RapWatch.dirty, Alerts.changed = true, true
end

function Alerts.list()
    local out = {}
    for key, a in pairs(RapWatch.history) do
        if key:sub(1, 6) == "alert|" and type(a) == "table" and type(a.at) == "number" then out[#out + 1] = a end
    end
    table.sort(out, function(a, b)
        if a.at ~= b.at then return a.at > b.at end
        return a.name < b.name
    end)
    return out
end

-- accept the new RAP: the hold ends and the alert goes away
function Alerts.confirm(a)
    local key = a.type .. "|" .. a.name
    local now = os.time()
    RapWatch.history["guard|" .. key] = { base = a.to, t = now, seen = now, held = false }
    RapWatch.history["alert|" .. key] = nil
    RapWatch.dirty, Alerts.changed = true, true
    RapWatch.save(true)
end

-- mute: drop from the queue, stop alerting, keep Smalls from adding it again
function Alerts.mute(typ, name)
    local key = typ .. "|" .. name
    S.muted[key] = true
    for i = #S.items, 1, -1 do
        if S.items[i].type == typ and S.items[i].name == name then table.remove(S.items, i) end
    end
    RapWatch.history["alert|" .. key] = nil
    RapWatch.dirty, Alerts.changed = true, true
    saveSettings()
    RapWatch.save(true)
end

function RapWatch.save(force)
    if not writefile or not RapWatch.dirty or (not force and os.time() - RapWatch.savedAt < 20) then return end
    local ok, data = pcall(HttpService.JSONEncode, HttpService, RapWatch.history)
    if ok and pcall(writefile, Config.RapHistoryFile, data) then
        RapWatch.dirty, RapWatch.savedAt = false, os.time()
    end
end

-- pure: next protector state for one item. base = RAP before the rise, held = percent buys use base.
function RapWatch.guard(g, value, now, pct, window, hold)
    if type(g) ~= "table" or type(g.base) ~= "number" or type(g.t) ~= "number" or type(g.seen) ~= "number" then
        return { base = value, t = now, seen = now, held = false }
    end
    local nextState = { base = g.base, t = g.t, seen = now, held = g.held == true, heldAt = g.heldAt }
    local limit = g.base * (1 + pct / 100)
    if nextState.held then
        -- released when the RAP comes back down, or after `hold` the new level is accepted
        if value < limit or now - (g.heldAt or now) >= hold then
            nextState.held, nextState.heldAt, nextState.base, nextState.t = false, nil, value, now
        end
    elseif pct > 0 and value >= limit and now - g.seen <= window then
        nextState.held, nextState.heldAt = true, now
    elseif value < g.base or now - g.t > window then
        nextState.base, nextState.t = value, now
    end
    return nextState
end

-- the RAP that percent limits may use, and whether the item is being held
function RapWatch.safe(typ, name, value)
    local g = RapWatch.history["guard|" .. typ .. "|" .. name]
    if S.protectPct > 0 and type(g) == "table" and g.held and os.time() - (g.heldAt or 0) < Config.RapHoldSeconds then
        return math.min(value, g.base), true
    end
    return value, false
end

function RapWatch.see(typ, name, value)
    if not current() or value <= 0 then return end
    local key = typ .. "|" .. name
    local old = RapWatch.history[key]
    local change, ref = RapWatch.judge(old, value, os.time(), S.alertPct, Config.RapAlertWindowSeconds)
    if ref ~= old then RapWatch.history[key], RapWatch.dirty = ref, true end
    local muted = isMuted(typ, name)
    local gkey = "guard|" .. key
    local before = RapWatch.history[gkey]
    local after = RapWatch.guard(before, value, os.time(), S.protectPct,
        Config.RapAlertWindowSeconds, Config.RapHoldSeconds)
    RapWatch.history[gkey], RapWatch.dirty = after, true
    local wasHeld = type(before) == "table" and before.held == true
    if after.held and not wasHeld and not muted then
        Alerts.add(typ, name, after.base, value, true)
        local text = ("PROTECTED %s: RAP rose %s -> %s, percent buys use %s"):format(
            displayName(typ, name), tostring(after.base), tostring(value), tostring(after.base))
        log("warning:", text)
        notify(text, "warn")
        Discord.send("WARNING " .. text)
    elseif wasHeld and not after.held then
        log(("protection released for %s at RAP %s"):format(displayName(typ, name), tostring(value)))
    end
    if change and not muted then
        Alerts.add(typ, name, old.v, value, false)
        local text = ("RAP %s %d%%: %s (%s -> %s)"):format(change > 0 and "up" or "down",
            math.floor(math.abs(change) + 0.5), displayName(typ, name), tostring(old.v), tostring(value))
        log("warning:", text)
        notify(text, "warn")
        Discord.send("WARNING " .. text)
    end
    RapWatch.save(false)
end

local function fetchRap(typ, name)
    if not Rap.controller then
        Rap.client = require(ReplicatedStorage.Shared.Inventory).Client
        Rap.controller = require(ReplicatedStorage.Controllers.Trading.RAPController)
    end
    local value = Rap.controller:GetRAP(typ, Rap.client:ItemToKey(typ, { Name = name, IsCustom = false }))
    return tonumber((tostring(value):gsub(",", "")))
end

function Rap.get(typ, name, timeout)
    local key = typ .. "|" .. name
    local hit = Rap.cache[key]
    if hit and os.clock() - hit.at < (hit.value and 60 or 15) then return hit.value end
    local job = Rap.jobs[key]
    if not job then
        job = {}
        Rap.jobs[key] = job
        task.spawn(function()
            local ok, value = pcall(fetchRap, typ, name)
            Rap.cache[key] = { value = ok and value or nil, at = os.clock() }
            if ok and value then pcall(RapWatch.see, typ, name, value) end
            Rap.jobs[key] = nil
            job.done = true
        end)
    end
    -- one shared back-off, so a long queue does not wait once per item on a dead server
    if timeout and not job.done and os.clock() >= Rap.stalledUntil then
        local t0 = os.clock()
        while not job.done and os.clock() - t0 < timeout do task.wait(0.1) end
        if not job.done then Rap.stalledUntil = os.clock() + 30 end
    end
    hit = Rap.cache[key]
    if hit and os.clock() - hit.at < (hit.value and 60 or 15) then return hit.value end
    return nil
end
-- Pure helpers (checkable without the game) ---------------------------------------

local function summarize(listings, typeFilter, search, catalogList, listedOnly)
    local map, out = {}, {}
    local q = (search or ""):lower()
    local function matches(display, name)
        return q == "" or display:lower():find(q, 1, true) ~= nil or name:lower():find(q, 1, true) ~= nil
    end
    for _, l in ipairs(listings) do
        local display = Config.BuyTypes[l.type] and l.type == typeFilter and displayName(l.type, l.name)
        if display and matches(display, l.name) then
            local key = l.type .. "|" .. l.name
            local e = map[key]
            if not e then
                e = { type = l.type, name = l.name, display = display, count = 0, min = l.price }
                map[key] = e
                out[#out + 1] = e
            end
            e.count += 1
            if l.price < e.min then e.min = l.price end
        end
    end
    if catalogList and not listedOnly then
        for _, c in ipairs(catalogList) do
            if c.type == typeFilter and Config.BuyTypes[c.type] and matches(c.display, c.name) then
                local key = c.type .. "|" .. c.name
                if not map[key] then
                    local e = { type = c.type, name = c.name, display = c.display, count = 0, min = nil }
                    map[key] = e
                    out[#out + 1] = e
                end
            end
        end
    end
    table.sort(out, function(a, b)
        if (a.count > 0) ~= (b.count > 0) then return a.count > 0 end -- listed first
        if a.display ~= b.display then return a.display < b.display end
        if a.name ~= b.name then return a.name < b.name end
        return a.type < b.type
    end)
    return out
end

local function findCandidates(listings, entry, skipIds, myUserId, limit)
    local out = {}
    for _, l in ipairs(listings) do
        if l.type == entry.type and l.name == entry.name and l.price <= limit
            and l.ownerId ~= myUserId and not skipIds[l.id] then
            out[#out + 1] = l
        end
    end
    table.sort(out, function(a, b) return a.price < b.price end)
    return out
end

-- returns true if an existing entry was replaced
local function upsertItem(items, entry)
    if isHardMuted(entry.type, entry.name) then return false end
    for i, e in ipairs(items) do
        if e.type == entry.type and e.name == entry.name then
            items[i] = entry
            return true
        end
    end
    items[#items + 1] = entry
    return false
end

-- highest price allowed when buying `pct` percent under RAP; nil when RAP is unusable
local function rapCeiling(rap, pct)
    if type(rap) ~= "number" or rap ~= rap or rap <= 0 then return nil end
    return rap * (1 - pct / 100)
end

-- Highest price a queue entry allows. An entry has a max price, a percent under RAP, or both;
-- a listing may meet either one. nil = nothing usable (percent only and RAP unknown).
local function entryLimit(entry, rap)
    local limit = entry.maxPrice
    if entry.rapPct then
        local c = rapCeiling(rap, entry.rapPct)
        if c and (not limit or c > limit) then limit = c end
    end
    return limit
end

local function limitText(entry)
    local bits = {}
    if entry.maxPrice then bits[#bits + 1] = ("max %s Tokens"):format(tostring(entry.maxPrice)) end
    if entry.rapPct then bits[#bits + 1] = ("%s%% under RAP"):format(tostring(entry.rapPct)) end
    return table.concat(bits, " or ")
end

local function collectListings(data)
    local out = {}
    for ownerKey, booth in pairs(data) do
        local ownerId = tonumber(ownerKey)
        if ownerId and type(booth) == "table" then
            for id, l in pairs(booth) do
                if type(id) == "string" and type(l) == "table" then
                    local name = l.ItemName or (type(l.Item) == "table" and l.Item.Name)
                    local price, amount = l.Price, l.Amount
                    if type(l.Type) == "string" and type(name) == "string"
                        and type(price) == "number" and price == price and price > 0
                        and (amount == nil or amount == 1) then
                        out[#out + 1] = { ownerId = ownerId, id = id, type = l.Type, name = name, price = price }
                    end
                end
            end
        end
    end
    return out
end

-- Server choice: a random joinable server with `floor` to `startAt` players.
-- `playing < maxPlayers` is checked against the maxPlayers the server list reports; this game's real cap is unknown here.
local function serverRank(playing, startAt, floor)
    local lo = math.min(floor, startAt)
    if playing > startAt or playing < lo then return nil end
    return startAt - playing
end

-- Every joinable server inside the size range has the same chance (reservoir pick).
local function pickServer(servers, isBlocked, ownJobId, startAt, floor)
    local choice, count = nil, 0
    for _, s in ipairs(servers) do
        local playing, cap = tonumber(s.playing), tonumber(s.maxPlayers)
        if type(s.id) == "string" and playing and cap and playing > 0 and playing < cap
            and s.id ~= ownJobId and not isBlocked(s.id) and serverRank(playing, startAt, floor) then
            count += 1
            if math.random(count) == 1 then choice = s end
        end
    end
    return choice, count
end

-- one pass over the listings instead of one pass per queued item (matters once the queue is big)
local function indexListings(listings)
    local idx = {}
    for _, l in ipairs(listings) do
        local key = l.type .. "|" .. l.name
        local b = idx[key]
        if not b then b = {}; idx[key] = b end
        b[#b + 1] = l
    end
    return idx
end

local function pruneVisited(visited, now, ttl)
    for id, at in pairs(visited) do
        if type(at) ~= "number" or now - at >= ttl then visited[id] = nil end
    end
end

-- Bulk select and shareable config (pure, checkable without the game) -----------------------

local function queueHas(items, typ, name)
    for _, e in ipairs(items) do
        if e.type == typ and e.name == name then return true end
    end
    return false
end

-- Ticked items in the Browse list. Session only: the queue is what persists.
local Bulk = { sel = {}, n = 0 }

function Bulk.has(typ, name) return Bulk.sel[typ .. "|" .. name] ~= nil end

-- returns on, capped. capped = the tick limit stopped it (on is then false)
function Bulk.toggle(typ, name)
    local key = typ .. "|" .. name
    if Bulk.sel[key] then
        Bulk.sel[key] = nil
        Bulk.n -= 1
        return false, false
    end
    if Bulk.n >= Config.MaxBulk then return false, true end
    Bulk.sel[key] = { type = typ, name = name, order = Bulk.n + 1 }
    Bulk.n += 1
    return true, false
end

function Bulk.clear()
    Bulk.sel, Bulk.n = {}, 0
end

function Bulk.list()
    local out = {}
    for _, t in pairs(Bulk.sel) do out[#out + 1] = t end
    table.sort(out, function(a, b)
        if a.type ~= b.type then return a.type < b.type end
        return a.name < b.name
    end)
    return out
end

function Bulk.breakdown()
    local counts, order = {}, {}
    for _, t in pairs(Bulk.sel) do
        if not counts[t.type] then counts[t.type] = 0; order[#order + 1] = t.type end
        counts[t.type] += 1
    end
    table.sort(order)
    for i, typ in ipairs(order) do order[i] = typ .. " x" .. counts[typ] end
    return table.concat(order, ", ")
end

-- One max price and one quantity for every ticked item. Existing queue entries of the same item are replaced.
-- returns added, updated, skipped (skipped = queue limit reached)
function Bulk.apply(items, price, rapPct, count)
    local added, updated, skipped = 0, 0, 0
    for _, t in ipairs(Bulk.list()) do
        local exists = queueHas(items, t.type, t.name)
        if isHardMuted(t.type, t.name) then
            skipped += 1
        elseif not exists and #items >= Config.MaxQueueItems then
            skipped += 1
        else
            upsertItem(items, { type = t.type, name = t.name, maxPrice = price, rapPct = rapPct, count = count, remaining = count })
            if exists then updated += 1 else added += 1 end
        end
    end
    return added, updated, skipped
end

-- Sync: functions that redraw settings widgets from S (used after an import)
local Sync = {}

-- Config code: "AB1." .. <adler32 of the json as 8 hex digits> .. "." .. base64(json)
local Share = {}
local B64 = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"
local B64REV = {}
for i = 1, #B64 do B64REV[B64:sub(i, i)] = i - 1 end

function Share.b64encode(data)
    local out = {}
    for i = 1, #data, 3 do
        local a, b, c = data:byte(i, i + 2)
        local v = a * 65536 + (b or 0) * 256 + (c or 0)
        local i1, i2 = bit32.rshift(v, 18) + 1, bit32.band(bit32.rshift(v, 12), 63) + 1
        local i3, i4 = bit32.band(bit32.rshift(v, 6), 63) + 1, bit32.band(v, 63) + 1
        out[#out + 1] = B64:sub(i1, i1) .. B64:sub(i2, i2) .. (b and B64:sub(i3, i3) or "=") .. (c and B64:sub(i4, i4) or "=")
    end
    return table.concat(out)
end

function Share.b64decode(s)
    if #s == 0 or #s % 4 ~= 0 then return nil end
    local out = {}
    for i = 1, #s, 4 do
        local c1, c2, c3, c4 = s:sub(i, i), s:sub(i + 1, i + 1), s:sub(i + 2, i + 2), s:sub(i + 3, i + 3)
        local v1, v2 = B64REV[c1], B64REV[c2]
        local v3 = c3 == "=" and 0 or B64REV[c3]
        local v4 = c4 == "=" and 0 or B64REV[c4]
        if not (v1 and v2 and v3 and v4) then return nil end
        if (c3 == "=" and c4 ~= "=") or ((c3 == "=" or c4 == "=") and i + 3 ~= #s) then return nil end
        local v = v1 * 262144 + v2 * 4096 + v3 * 64 + v4
        out[#out + 1] = string.char(bit32.rshift(v, 16))
        if c3 ~= "=" then out[#out + 1] = string.char(bit32.band(bit32.rshift(v, 8), 255)) end
        if c4 ~= "=" then out[#out + 1] = string.char(bit32.band(v, 255)) end
    end
    return table.concat(out)
end

function Share.adler(str)
    local a, b = 1, 0
    for i = 1, #str do
        a = (a + str:byte(i)) % 65521
        b = (b + a) % 65521
    end
    return ("%04x%04x"):format(b, a)
end

function Share.encode(state)
    local q = {}
    for _, e in ipairs(state.items) do q[#q + 1] = { e.type, e.name, e.maxPrice or 0, e.count, e.rapPct or 0 } end
    local json = HttpService:JSONEncode({
        v = 1, q = q,
        s = { autoHop = state.autoHop, stay = state.staySeconds, start = state.hopStart, floor = state.hopFloor },
    })
    return "AB1." .. Share.adler(json) .. "." .. Share.b64encode(json)
end

local function clampInt(v, lo, hi)
    if type(v) == "number" and v == v then return math.clamp(math.floor(v), lo, hi) end
    return nil
end

-- returns { items = { {type,name,maxPrice,count}, ... }, settings = {...}, skipped = n } or nil, reason
function Share.decode(code)
    if type(code) ~= "string" then return nil, "Paste a config code first" end
    code = code:gsub("%s", "")
    if code == "" then return nil, "Paste a config code first" end
    if #code > 400000 then return nil, "Code is too long" end
    local sum, body = code:match("^AB1%.(%x%x%x%x%x%x%x%x)%.([%w%+/=]+)$")
    if not sum then return nil, "Not an autobuy config code" end
    local json = Share.b64decode(body)
    if not json then return nil, "Code is damaged (not valid base64)" end
    if Share.adler(json) ~= sum:lower() then return nil, "Code is damaged or was edited (checksum mismatch)" end
    local ok, d = pcall(HttpService.JSONDecode, HttpService, json)
    if not ok or type(d) ~= "table" then return nil, "Code is damaged (unreadable data)" end
    if d.v ~= 1 then return nil, "Code is from a different version of the script" end
    if type(d.q) ~= "table" then return nil, "Code has no queue" end

    local items, skipped = {}, 0
    for _, e in ipairs(d.q) do
        local typ, name, price, count, pct = nil, nil, nil, nil, nil
        if type(e) == "table" then typ, name, price, count, pct = e[1], e[2], e[3], e[4], e[5] end
        if type(price) ~= "number" or price ~= price or price <= 0 or price >= 1e15 then price = nil end
        if type(pct) ~= "number" or pct ~= pct or pct <= 0 or pct >= 100 then pct = nil end
        if type(typ) == "string" and Config.BuyTypes[typ]
            and type(name) == "string" and #name >= 1 and #name <= 120
            and (price or pct)
            and type(count) == "number" and count == count and count >= 1
            and #items < Config.MaxQueueItems then
            items[#items + 1] = { type = typ, name = name, maxPrice = price, rapPct = pct, count = math.clamp(math.floor(count), 1, 999) }
        else
            skipped += 1
        end
    end
    if #items == 0 and #d.q > 0 then return nil, "No valid items in this code" end

    local st = type(d.s) == "table" and d.s or {}
    local settings = {}
    if type(st.autoHop) == "boolean" then settings.autoHop = st.autoHop end
    settings.staySeconds = clampInt(st.stay, 1, 600)
    settings.hopStart = clampInt(st.start, 1, 100)
    settings.hopFloor = clampInt(st.floor, 1, 100)
    return { items = items, settings = settings, skipped = skipped }
end

function Share.describe(parsed)
    local st = parsed.settings
    local bits = { ("Valid: %d item(s)"):format(#parsed.items) }
    if parsed.skipped > 0 then bits[#bits + 1] = ("%d skipped"):format(parsed.skipped) end
    if st.hopStart then bits[#bits + 1] = ("random hop, %d down to %d players"):format(st.hopStart, math.min(st.hopFloor or 1, st.hopStart)) end
    if st.staySeconds then bits[#bits + 1] = ("stay %ds"):format(st.staySeconds) end
    if st.autoHop ~= nil then bits[#bits + 1] = "auto-hop " .. (st.autoHop and "on" or "off") end
    return table.concat(bits, "  |  ")
end

-- Applies a decoded config to S. Replace mode also takes the hop settings; merge mode only adds to the queue.
-- Progress always starts fresh (remaining = count). returns number of queue entries added, number skipped by the queue limit
function Share.apply(parsed, merge)
    if not merge then S.items = {} end
    local before, skipped = #S.items, 0
    for _, e in ipairs(parsed.items) do
        if not queueHas(S.items, e.type, e.name) and #S.items >= Config.MaxQueueItems then
            skipped += 1
        else
            upsertItem(S.items, { type = e.type, name = e.name, maxPrice = e.maxPrice, rapPct = e.rapPct, count = e.count, remaining = e.count })
        end
    end
    if not merge then
        local st = parsed.settings
        if st.autoHop ~= nil then S.autoHop = st.autoHop end
        if st.staySeconds then S.staySeconds = st.staySeconds end
        if st.hopStart then S.hopStart = st.hopStart end
        if st.hopFloor then S.hopFloor = st.hopFloor end
    end
    return #S.items - before, skipped
end

-- Visited memory (jobId -> unix time of arrival; entries expire) ------------------------

local function loadVisited()
    local visited, now = {}, os.time()
    local hasFile = isfile and readfile and isfile(Config.VisitedFile)
    if hasFile then
        local ok, decoded = pcall(function() return HttpService:JSONDecode(readfile(Config.VisitedFile)) end)
        if ok and type(decoded) == "table" then
            -- the old format stored `true`; those entries carry no time, so they are dropped
            for id, at in pairs(decoded) do
                if type(id) == "string" and type(at) == "number" then visited[id] = at end
            end
        end
    else
        for _, id in ipairs(Config.SeedVisitedJobIds) do visited[id] = now end
    end
    pruneVisited(visited, now, Config.VisitedTtlSeconds)
    return visited
end

local function saveVisited(visited)
    if writefile then pcall(writefile, Config.VisitedFile, HttpService:JSONEncode(visited)) end
end

-- Game access -------------------------------------------------------------------

local boothRep, invRep

-- Diagnostics: the last step reached, so a freeze can be located from the Log tab.
local Trace = { build = "trace-30", stage = "starting", at = os.clock() }
function Trace.mark(stage) Trace.stage, Trace.at = stage, os.clock() end

-- WaitReplion can yield past its timeout on some servers, so it runs on its own thread and we
-- enforce the deadline here. A wait that is still pending is reused, never stacked.
local replionWaits = {}
local function waitReplion(name, timeout)
    local w = replionWaits[name]
    if not w then
        w = { done = false }
        replionWaits[name] = w
        task.spawn(function()
            local ok, rep = pcall(function()
                return require(ReplicatedStorage.Packages.Replion).Client:WaitReplion(name)
            end)
            if ok then w.rep = rep else w.err = tostring(rep) end
            w.done = true
        end)
    end
    local t0 = os.clock()
    while not w.done and os.clock() - t0 < timeout do task.wait(0.1) end
    if w.done and not w.rep then replionWaits[name] = nil end -- failed: try fresh next time
    return w.rep, w.err
end

local function getBoothRep()
    if boothRep then return boothRep end
    local rep, err = waitReplion("BoothListings", Config.ReplionTimeout)
    if rep then
        boothRep = rep
        return rep
    end
    return nil, err and ("Booth data error: " .. err) or "No booth data from this server"
end

local function getTokens()
    if not invRep then
        invRep = waitReplion("Inventory", 3)
    end
    if invRep then
        local ok, v = pcall(function() return invRep:Get("Tokens") end)
        if ok then return type(v) == "number" and v or nil end -- nil = not loaded yet, never a fake 0
    end
    return nil
end

-- Buys through the game's own BoothController.PurchaseListing(owner, listingId).
local function buyViaGame(owner, listingId)
    local api = require(ReplicatedStorage.Controllers.Booth.BoothController)
    if type(api) ~= "table" or type(api.PurchaseListing) ~= "function" then
        error("BoothController.PurchaseListing not reachable")
    end
    return api:PurchaseListing(owner, listingId)
end

-- Is the game finished loading after a hop? Character, PlayerGui, the booth controller module and
-- the inventory data must all exist before anything is bought. Returns true, or false + what is missing.
local function gameReady()
    Trace.mark("ready check: character and booth controller")
    local lp = Players.LocalPlayer
    local char = lp.Character
    if not (char and char:FindFirstChild("HumanoidRootPart")) then return false, "character" end
    if not lp:FindFirstChild("PlayerGui") then return false, "interface" end
    local ok, api = pcall(function() return require(ReplicatedStorage.Controllers.Booth.BoothController) end)
    if not (ok and type(api) == "table" and type(api.PurchaseListing) == "function") then
        return false, "booth controller"
    end
    Trace.mark("ready check: inventory")
    if getTokens() == nil then return false, "inventory" end
    return true
end

-- Hopping -----------------------------------------------------------------------

local visited = loadVisited()
local hop = {
    active = false,      -- a hop round is in progress
    pending = nil,       -- jobId of a teleport we started and have not seen fail
    cache = nil, cacheAt = 0, lastFetchAt = 0, lastListSize = 0,
    cooldown = {},       -- jobId -> os.clock() until which it is skipped (tried / failed)
}
local hopNow = false     -- set by the "Hop now" button, consumed by the main loop

local httpRequest = request or http_request or (syn and syn.request) or (http and http.request)

-- Every hop is a fresh Lua state, so the list and the rate limit are kept on disk.
local serverStore = { at = 0, list = {}, blockedUntil = 0 }
if isfile and readfile and isfile(Config.ServerFile) then
    local ok, d = pcall(function() return HttpService:JSONDecode(readfile(Config.ServerFile)) end)
    if ok and type(d) == "table" and type(d.at) == "number" and type(d.list) == "table"
        and type(d.blockedUntil) == "number" then
        serverStore = d
        hop.lastListSize = #d.list
    end
end

local function saveServers()
    if writefile then pcall(writefile, Config.ServerFile, HttpService:JSONEncode(serverStore)) end
end

local function fetchServers()
    if not httpRequest then return {}, "executor has no request()" end
    local all, cursor, usable = {}, nil, 0
    for page = 1, Config.ServerListPages do
        Trace.mark("hop: fetching server page " .. page)
        local url = ("https://games.roblox.com/v1/games/%d/servers/Public?sortOrder=Desc&excludeFullGames=true&limit=100%s")
            :format(Config.PlaceId, cursor and ("&cursor=" .. HttpService:UrlEncode(cursor)) or "")
        local ok, res = pcall(httpRequest, { Url = url, Method = "GET" })
        if not ok or type(res) ~= "table" then return all, "server list request failed (no response)" end
        if res.StatusCode == 429 then
            -- each 429 in a row doubles the wait, up to 15 minutes
            serverStore.strikes = math.min((tonumber(serverStore.strikes) or 0) + 1, 4)
            local wait = math.min(Config.RateLimitSeconds * 2 ^ (serverStore.strikes - 1), 900)
            serverStore.blockedUntil = os.time() + wait
            saveServers()
            return all, ("server list rate limited (429), no new requests for %d s"):format(wait)
        end
        if res.StatusCode ~= 200 then
            return all, ("server list request failed (%s)"):format(tostring(res.StatusCode))
        end
        local dOk, body = pcall(HttpService.JSONDecode, HttpService, res.Body)
        if not dOk or type(body) ~= "table" or type(body.data) ~= "table" then
            return all, "bad server list body"
        end
        serverStore.strikes = 0
        for _, sv in ipairs(body.data) do
            -- only the fields pickServer and the status line need
            all[#all + 1] = { id = sv.id, playing = sv.playing, maxPlayers = sv.maxPlayers }
            if type(sv.playing) == "number" and sv.playing <= S.hopStart and sv.playing >= S.hopFloor then usable += 1 end
        end
        cursor = body.nextPageCursor
        if not cursor or usable >= Config.EnoughCandidates then break end
        task.wait(1)
    end
    return all
end

local function getServers(force)
    local age = os.time() - serverStore.at
    local have = #serverStore.list > 0
    if not force and have and age < Config.ServerCacheSeconds then return serverStore.list end
    if os.time() < serverStore.blockedUntil then
        return (have and age < Config.ServerStaleSeconds) and serverStore.list or {}
    end
    hop.lastFetchAt = os.clock()
    local list, err = fetchServers()
    if #list > 0 then
        serverStore.at, serverStore.list, hop.lastListSize = os.time(), list, #list
        saveServers()
        return list, err
    end
    return (have and age < Config.ServerStaleSeconds) and serverStore.list or {}, err
end

local function isBlocked(id)
    local at = visited[id]
    if at and os.time() - at < Config.VisitedTtlSeconds then return true end
    local cd = hop.cooldown[id]
    return cd ~= nil and cd > os.clock()
end

local function freshVisitedCount()
    local n, now = 0, os.time()
    for _, at in pairs(visited) do
        if now - at < Config.VisitedTtlSeconds then n += 1 end
    end
    return n
end

local function coolingCount()
    local n, now = 0, os.clock()
    for _, t in pairs(hop.cooldown) do
        if t > now then n += 1 end
    end
    return n
end

-- seconds until the soonest visited server unlocks, or nil when none is locked
local function nextUnlockSeconds()
    local soonest, now = nil, os.time()
    for _, at in pairs(visited) do
        local left = Config.VisitedTtlSeconds - (now - at)
        if left > 0 and (not soonest or left < soonest) then soonest = left end
    end
    return soonest
end

-- "100", "1k", "2.5m", "1,000" -> number, or nil
local function parseAmount(text)
    local num, suffix = tostring(text):lower():gsub("[,%s]", ""):match("^(%d*%.?%d+)([km]?)$")
    num = tonumber(num)
    if not num then return nil end
    return num * (suffix == "k" and 1e3 or suffix == "m" and 1e6 or 1)
end

-- "Common=10, Rare=15, default=20" -> { common = 10, rare = 15, default = 20 }, or nil + the bad part
local function parseRules(text)
    local rules, count = {}, 0
    for part in tostring(text):gmatch("[^,;]+") do
        if part:match("%S") then
            local key, value = part:match("^%s*(.-)%s*=%s*(%d*%.?%d+)%s*%%?%s*$")
            value = tonumber(value)
            if not key or key == "" or not value or value <= 0 or value >= 100 then return nil, part end
            rules[key:lower()] = value
            count += 1
        end
    end
    if count == 0 then return nil, "(empty)" end
    return rules
end

-- rows of text -> { {lo, hi, pct}, ... }, or nil + message. Blank rows are ignored.
local function parseBands(rows)
    local out = {}
    for i, row in ipairs(rows) do
        if (row.min .. row.max .. row.pct):match("%S") then
            local lo, hi = parseAmount(row.min), parseAmount(row.max)
            local pct = tonumber((row.pct:gsub("[%%%s]", "")))
            if not lo or not hi or lo > hi or not pct or pct <= 0 or pct >= 100 then
                return nil, "Price range row " .. i .. " needs From, To and a % from 1 to 99."
            end
            out[#out + 1] = { lo = lo, hi = hi, pct = pct }
        end
    end
    if #out == 0 then return nil, "Fill in at least one price range." end
    return out
end

local function bandPct(bands, rap)
    for _, b in ipairs(bands) do
        if rap >= b.lo and rap <= b.hi then return b.pct end
    end
    return nil
end

-- Discord bot bridge ------------------------------------------------------------
-- Talks to bot.py: uploads under-RAP listings and command results, receives commands.
-- buildGui fills Bridge.handlers, which keeps its locals out of this block.
local Bridge = { outbox = {}, sent = {}, handlers = {}, syncing = false, reporting = false, lastError = nil }

function Bridge.private172(url)
    local second = tonumber(url:match("^http://172%.(%d+)%.%d+%.%d+:%d+/?$"))
    return second ~= nil and second >= 16 and second <= 31
end

function Bridge.valid(url)
    if type(url) ~= "string" then return false end
    return url:match("^https://[%w%.%-]+[:%d]*/?$") ~= nil
        or url:match("^http://192%.168%.%d+%.%d+:%d+/?$") ~= nil
        or url:match("^http://10%.%d+%.%d+%.%d+:%d+/?$") ~= nil -- hotspots and some routers
        or Bridge.private172(url)
        or url:match("^http://127%.0%.0%.1:%d+/?$") ~= nil
end

function Bridge.enabled()
    return httpRequest ~= nil and Bridge.valid(S.botUrl) and S.botKey ~= ""
end

function Bridge.push(event)
    if #Bridge.outbox >= 200 then table.remove(Bridge.outbox, 1) end
    Bridge.outbox[#Bridge.outbox + 1] = event
end

local function fail(why)
    if why ~= Bridge.lastError then log("bot bridge:", why) end
    Bridge.lastError = why
end

function Bridge.sync()
    if not Bridge.enabled() or Bridge.syncing then return end
    Bridge.syncing = true
    local ok, err = pcall(function()
        local batch = {}
        -- deals wait for the report to finish, so one server arrives as one card
        for _, event in ipairs(Bridge.outbox) do
            if #batch >= 50 then break end
            if not (Bridge.reporting and event.kind == "deal") then batch[#batch + 1] = event end
        end
        local status = Bridge.handlers.status and Bridge.handlers.status() or {}
        local body = HttpService:JSONEncode({ status = status, events = batch })
        local res = httpRequest({
            Url = (S.botUrl:gsub("/$", "")) .. "/sync", Method = "POST",
            Headers = { ["Content-Type"] = "application/json", ["X-Key"] = S.botKey }, Body = body,
        })
        if type(res) ~= "table" or res.StatusCode ~= 200 then
            fail("request failed (" .. tostring(type(res) == "table" and res.StatusCode or "no response") .. ")")
            return
        end
        -- only drop what the bot accepted
        for _, event in ipairs(batch) do
            local at = table.find(Bridge.outbox, event)
            if at then table.remove(Bridge.outbox, at) end
        end
        if Bridge.lastError or not Bridge.linked then log("bot bridge: connected") end
        Bridge.lastError, Bridge.linked = nil, true
        local data = HttpService:JSONDecode(res.Body)
        if data.config and Rules.apply(data.config) then
            saveSettings()
            Bridge.sent = {}
            log("bot bridge: rules updated from Discord")
        end
        -- servers other scanners are using are skipped like recently tried ones
        for _, job in ipairs(type(data.avoid) == "table" and data.avoid or {}) do
            hop.cooldown[job] = os.clock() + Config.AttemptCooldownSeconds
        end
        for _, c in ipairs(type(data.commands) == "table" and data.commands or {}) do
            local handler = type(c) == "table" and Bridge.handlers[c.name]
            if handler and c.name ~= "status" and c.name ~= "listings" then
                local okRun, text = pcall(handler, tostring(c.arg or ""))
                if not okRun or text then
                    Bridge.push({ kind = "result", command = c.name, text = okRun and text or ("error: " .. tostring(text)) })
                end
            end
        end
    end)
    if not ok then fail("error: " .. tostring(err):sub(1, 120)) end
    Bridge.syncing = false
end

-- asset id of an item's picture, from the same ItemLoader info the Smalls tiers come from
function Bridge.icon(typ, name)
    local ok, id = pcall(function()
        local loader = require(ReplicatedStorage.Common.ItemsUtil.ItemLoader)
        local category = typ == "Sword" and "swords" or typ == "Explosion" and "explosions"
        local info = category and loader[category][name]
        return info and tostring(info.icon):match("%d+")
    end)
    return ok and id or nil
end

-- queues every listing in this server priced under RAP; everything else is ignored
function Bridge.report(listings)
    if Bridge.reporting or not Bridge.enabled() or not S.dealsOn then return end
    Bridge.reporting = true
    local ok, err = pcall(function()
        -- the Smalls price ranges decide what gets sent: no matching range, nothing sent
        local bands, problem = parseBands(S.bands)
        if not bands then
            if problem ~= Bridge.bandProblem then log("bot posts paused:", problem) end
            Bridge.bandProblem = problem
            return
        end
        Bridge.bandProblem = nil
        local myId = Players.LocalPlayer.UserId
        -- running totals for this server, so an empty channel can be explained
        local c = Bridge.counts or { checked = 0, sent = 0, noRange = 0, notUnder = 0, noRap = 0 }
        Bridge.counts = c
        local noRap = 0
        local samples = {} -- RAP values that changed, for the bot's price history
        Bridge.rapSent = Bridge.rapSent or {}
        for _, l in ipairs(listings) do
            local key = tostring(l.id) .. ":" .. tostring(l.price)
            if Config.BuyTypes[l.type] and S.dealTypes[l.type] ~= false
                and (S.dealMaxPrice == 0 or l.price <= S.dealMaxPrice) and l.ownerId ~= myId and not Bridge.sent[key] and not isMuted(l.type, l.name) then
                local override = S.overrides[l.type .. "|" .. l.name]
                local rap = override or Rap.get(l.type, l.name, 1)
                local from = Players:GetPlayerByUserId(l.ownerId)
                if from and Rules.ignored(from.Name) then
                    Bridge.sent[key], rap = true, nil
                    noRap -= 1
                end
                if rap then
                    Bridge.sent[key] = true
                    if not override then rap = RapWatch.safe(l.type, l.name, rap) end
                    local rapKey = l.type .. "|" .. l.name
                    if not override and Bridge.rapSent[rapKey] ~= rap and #samples < 200 then
                        Bridge.rapSent[rapKey] = rap
                        samples[#samples + 1] = { type = l.type, name = l.name, item = displayName(l.type, l.name), rap = rap }
                    end
                    local need = Rules.byName(S.itemRules or {}, l.name, displayName(l.type, l.name)) or bandPct(bands, rap)
                    local under = (rap - l.price) / rap * 100
                    c.checked += 1
                    if not need then
                        c.noRange += 1
                    elseif not (l.price < rap and under >= math.max(need, S.dealMinPct)) then
                        c.notUnder += 1
                    else
                        c.sent += 1
                    end
                    Bridge.checked = (Bridge.checked or 0) + 1
                    local good = need and l.price < rap and under >= math.max(need, S.dealMinPct)
                    if not good and Rules.watched(l.name, displayName(l.type, l.name)) then
                        Bridge.push({ kind = "watchhit", name = l.name, type = l.type, item = displayName(l.type, l.name),
                            price = l.price, rap = rap, job = game.JobId, seller = from and from.Name or "?" })
                    end
                    if good then
                        local seller = Players:GetPlayerByUserId(l.ownerId)
                        S.statDeals += 1
                        Bridge.push({ kind = "deal", icon = Bridge.icon(l.type, l.name),
                            display = seller and seller.DisplayName or nil, name = l.name, override = override ~= nil, type = l.type, item = displayName(l.type, l.name), price = l.price,
                            rap = rap, seller = seller and seller.Name or "?", job = game.JobId,
                            players = #Players:GetPlayers() })
                    end
                else
                    noRap += 1
                    if Rap.stalledUntil > os.clock() then break end
                end
            end
        end
        if #samples > 0 then Bridge.push({ kind = "rap", items = samples }) end
        c.noRap = noRap
        local line = ("checked %d listings: %d sent, %d outside your ranges, %d not far enough under, %d no RAP yet"):format(
            c.checked, c.sent, c.noRange, c.notUnder, c.noRap)
        if #listings > 0 and not Bridge.lastReport then log("bot posts,", line) end
        if #listings > 0 then Bridge.lastReport = line end
    end)
    if not ok then log("deal report error:", tostring(err)) end
    Bridge.reporting = false
end

-- why the bridge is silent, or nil when it can send
function Bridge.offReason()
    if not httpRequest then return "this executor has no request()" end
    if not Bridge.valid(S.botUrl) then return S.botUrl == "" and "no bot URL saved on this device" or "bot URL not accepted" end
    if S.botKey == "" then return "no bridge key saved on this device" end
    return nil
end

function Bridge.run()
    local said
    while current() do
        local why = Bridge.offReason() or "on, connecting..."
        if why ~= said then log("bot bridge:", why) said = why end
        if Bridge.enabled() then
            if not Bridge.reporting and Bridge.handlers.listings then
                task.spawn(Bridge.report, Bridge.handlers.listings())
            end
            Bridge.sync()
        end
        task.wait(3)
    end
end

-- called before a teleport: finish the deal report and upload it
function Bridge.flush()
    if not Bridge.enabled() then return end
    if Bridge.handlers.listings and not Bridge.reporting then task.spawn(Bridge.report, Bridge.handlers.listings()) end
    local t0 = os.clock()
    while (Bridge.reporting or Bridge.syncing) and os.clock() - t0 < 10 do task.wait(0.1) end
    if #Bridge.outbox > 0 then Bridge.sync() end
end

local function doHop(forced)
    if hop.active then return end
    local function wanted() return current() and (forced or S.running) end
    hop.active = true
    S.statHops += 1
    visited[game.JobId] = os.time()
    pruneVisited(visited, os.time(), Config.VisitedTtlSeconds)
    saveVisited(visited)
    saveSettings()
    RapWatch.save(true)
    Discord.flush(5)
    Bridge.flush()

    local attempts = 0
    while wanted() and attempts < Config.MaxHopAttempts do
        Trace.mark("hop: fetching servers and teleporting")
        local servers, err = getServers(false)
        if err then log(err) end
        local choice, pool = pickServer(servers, isBlocked, game.JobId, S.hopStart, S.hopFloor)
        if not choice and os.clock() - hop.lastFetchAt > 30 then
            servers, err = getServers(true) -- the cached list may be stale, look once more
            if err then log(err) end
            choice, pool = pickServer(servers, isBlocked, game.JobId, S.hopStart, S.hopFloor)
        end
        local blocked = serverStore.blockedUntil - os.time()
        if not choice and blocked > 0 then
            -- waiting out a rate limit does not use up a hop attempt
            setStatus("Rate limited by Roblox, waiting before asking again...")
            Trace.mark("hop: waiting out rate limit")
            task.wait(math.min(blocked, 5))
            continue
        end
        attempts += 1
        if not choice then
            setStatus(("No usable server (seen %d, visited %d, cooling %d), retrying..."):format(
                #servers, freshVisitedCount(), coolingCount()))
            task.wait(6)
        else
            setStatus(("Hopping to a random server with %s/%s players (1 of %d)..."):format(
                tostring(choice.playing), tostring(choice.maxPlayers), pool))
            hop.cooldown[choice.id] = os.clock() + Config.AttemptCooldownSeconds
            hop.pending = choice.id
            Bridge.sync() -- tell the other scanners where this one is going
            local ok, terr = pcall(TeleportService.TeleportToPlaceInstance, TeleportService,
                Config.PlaceId, choice.id, Players.LocalPlayer)
            if not ok then
                log("teleport call failed:", tostring(terr))
                hop.pending = nil
            else
                -- If the teleport works this script is destroyed with the old server.
                -- If we are still here, either TeleportInitFailed cleared `pending` or it timed out.
                local t0 = os.clock()
                while wanted() and hop.pending == choice.id and os.clock() - t0 < Config.TeleportTimeoutSeconds do
                    Trace.mark("hop: waiting for teleport")
                    task.wait(0.25)
                end
                if hop.pending == choice.id then
                    log("teleport timed out, trying another server")
                    hop.pending = nil
                end
            end
        end
    end
    hop.pending = nil
    hop.active = false
    if wanted() then setStatus(("Hop gave up after %d attempts"):format(attempts)) end
end

-- Auto-run helpers --------------------------------------------------------------

local QUEUE_LINE = ('pcall(function() local e=(getgenv and getgenv()) or _G e.WrenchAutoBuyQueued=true loadstring(readfile("%s"))() end)'):format(Config.ScriptFile)
local BOOT_LINE = ('pcall(function() loadstring(readfile("%s"))() end)'):format(Config.ScriptFile)
local AUTOEXEC_DIRS = { "../autoexec/", "../Autoexecute/", "../autoexecute/", "../Autoexec/" }

local function installAutoRun()
    if not (writefile and isfile) then return false, "Your executor has no writefile/isfile." end
    for _, dir in ipairs(AUTOEXEC_DIRS) do
        local path = dir .. "autobuy_boot.lua"
        local ok = pcall(writefile, path, BOOT_LINE)
        if ok and isfile(path) then return true, path end
    end
    return false, "Your executor won't let scripts write to its autoexec folder, so it can't start itself on a fresh join. It still restarts itself after every hop."
end

local function removeAutoRun()
    if S.autoRunPath and delfile and isfile and isfile(S.autoRunPath) then pcall(delfile, S.autoRunPath) end
    S.autoRunPath = nil
end

-- Startup gates ------------------------------------------------------------------

if not game:IsLoaded() then game.Loaded:Wait() end

local queuedRun = env.WrenchAutoBuyQueued == true
env.WrenchAutoBuyQueued = false
loadSettings()

do -- drop hardcoded mutes that are already queued
    local removed = 0
    for i = #S.items, 1, -1 do
        if isHardMuted(S.items[i].type, S.items[i].name) then
            table.remove(S.items, i)
            removed += 1
        end
    end
    if removed > 0 then
        log("removed hardcoded mutes from the queue:", removed)
        saveSettings()
    end
end
task.spawn(function() -- report list names that match nothing, so typos are visible
    local known = {}
    for _, c in ipairs(getCatalog()) do
        known[(c.type .. "|" .. c.name):lower()] = true
        known[(c.type .. "|" .. c.display):lower()] = true
    end
    local missing = {}
    for _, line in ipairs(HardMuteNames) do
        if not known[line:lower()] then missing[#missing + 1] = line end
    end
    log(("hardcoded mutes: %d listed, %d not found in the catalog"):format(#HardMuteNames, #missing))
    if #missing > 0 then log("not found:", table.concat(missing, ", "):sub(1, 600)) end
end)

if queuedRun and S.closed then
    log("window was closed by the user, not restarting after teleport")
    return
end
if game.PlaceId ~= Config.PlaceId then
    log("wrong PlaceId", game.PlaceId, "- stopping")
    return
end

env.WrenchAutoBuyRun = runId   -- any older copy of this script stops itself
S.closed = false
saveSettings()

-- We arrived here, so this server counts as visited from now on (and not before).
visited[game.JobId] = os.time()
saveVisited(visited)

-- Restart this script after any teleport (hops, game teleports) while the window is open.
local queueTeleport = queue_on_teleport or queueonteleport or (syn and syn.queue_on_teleport)
if queueTeleport and readfile then
    pcall(queueTeleport, QUEUE_LINE)
else
    log("WARNING: queue_on_teleport/readfile missing, script will not survive hops")
end

-- A failed teleport (full server, flooded, etc.) must release the hop loop right away.
conns[#conns + 1] = TeleportService.TeleportInitFailed:Connect(function(_, result, msg)
    log("teleport failed:", tostring(result), tostring(msg))
    hop.pending = nil
end)

-- Smalls page: finds catalog items of one type inside a RAP range, then ticks or queues them.
local function buildSmallsPage(ui)
    local C, make, label, button, inputBox = ui.C, ui.make, ui.label, ui.button, ui.inputBox
    local page = make("ScrollingFrame", {
        Size = UDim2.new(1, 0, 1, 0), BackgroundTransparency = 1, BorderSizePixel = 0, ScrollBarThickness = 3,
        CanvasSize = UDim2.new(), AutomaticCanvasSize = Enum.AutomaticSize.Y, ScrollingDirection = Enum.ScrollingDirection.Y,
    }, ui.page)
    make("UIListLayout", { Padding = UDim.new(0, 6), SortOrder = Enum.SortOrder.LayoutOrder }, page)

    local order = 0
    local function block(height)
        order += 1
        return make("Frame", { Size = UDim2.new(1, 0, 0, height), LayoutOrder = order, BackgroundTransparency = 1, BorderSizePixel = 0 }, page)
    end
    local function text(parent, value, size, color, y, height)
        local t = label(parent, value, size, color, Enum.Font.GothamMedium)
        t.Position, t.Size = UDim2.new(0, 12, 0, y), UDim2.new(1, -24, 0, height)
        t.TextWrapped, t.TextTruncate = true, Enum.TextTruncate.None
        return t
    end
    local function heading(value) text(block(20), value, 14, C.accent, 2, 18) end
    local function field(parent, title, x, w, value)
        local t = label(parent, title, 11, C.sub, Enum.Font.GothamMedium)
        t.Position, t.Size = UDim2.new(x, 10, 0, 0), UDim2.new(w, -16, 0, 14)
        local box = inputBox(parent, title, UDim2.new(x, 10, 0, 16), UDim2.new(w, -16, 0, 30))
        box.Text = value
        return box
    end
    local function wideButton(parent, value, y, base, textColor)
        local b = button(value, parent, UDim2.new(1, -20, 0, 34), base, textColor)
        b.Position = UDim2.new(0, 10, 0, y)
        return b
    end

    heading("1. What are you looking for?")
    local typeBtn = wideButton(block(34), "", 0, C.card, C.text)

    heading("2. Price ranges (also what the bot posts)")
    text(block(28), "Each row: items with RAP From - To are bought at that % under. Leave unused rows empty.", 11, C.sub, 0, 28)
    local bandBoxes = {}
    for i, band in ipairs(S.bands) do
        local row = block(46)
        bandBoxes[i] = {
            min = field(row, "From RAP", 0, 0.34, band.min),
            max = field(row, "To RAP", 0.34, 0.34, band.max),
            pct = field(row, "% under", 0.68, 0.32, band.pct),
        }
    end

    heading("3. Which tiers?")
    text(block(16), "Tap a tier to turn it ON or OFF.", 11, C.sub, 0, 14)
    order += 1
    local tierList = make("Frame", { Size = UDim2.new(1, 0, 0, 0), AutomaticSize = Enum.AutomaticSize.Y, LayoutOrder = order, BackgroundTransparency = 1, BorderSizePixel = 0 }, page)
    make("UIListLayout", { Padding = UDim.new(0, 5), SortOrder = Enum.SortOrder.LayoutOrder }, tierList)

    heading("4. Add them")
    local qtyBox = field(block(46), "How many of each item", 0, 1, S.smallQty)
    local queueBtn = wideButton(block(34), "Add matches to queue", 0, C.accent, C.onAccent)
    local tickBtn = wideButton(block(34), "Just tick them (set price on Browse)", 0, C.card, C.text)
    local info = text(block(66), "Then press START at the bottom to begin buying.", 12, C.sub, 0, 64)

    local categories = { Sword = "swords", Explosion = "explosions" }
    local typeNames = { Sword = "Swords", Emote = "Emotes", Explosion = "Explosions" }
    local types, scanning, cancel = { "Sword", "Emote", "Explosion" }, false, false
    local function itemInfos(typ)
        local ok, loader = pcall(function() return require(ReplicatedStorage.Common.ItemsUtil.ItemLoader) end)
        local src = ok and type(loader) == "table" and categories[typ] and loader[categories[typ]]
        return type(src) == "table" and src or {}
    end
    local function tierOf(meta)
        local v = type(meta) == "table" and meta[Config.TierField]
        return type(v) == "string" and v or "No tier"
    end

    -- saved choice for one tier; first use carries over the old "Limited=50, default=20" text rules
    local function choice(typ, tier)
        local key = typ .. "|" .. tier
        local c = S.tiers[key]
        if not c then
            local old = parseRules(S.rarityRules) or {}
            local pct = old[tier:lower()] or old.default
            c = { on = pct ~= nil, pct = tostring(pct or 20) }
            S.tiers[key] = c
        end
        return c
    end

    local shownTiers = {}
    local function drawTiers()
        local typ = S.smallType
        typeBtn.Text = "Item type: " .. typeNames[typ] .. "  (tap to change)"
        for _, child in ipairs(tierList:GetChildren()) do
            if child:IsA("GuiObject") then child:Destroy() end
        end
        local set, names = {}, {}
        for _, meta in pairs(itemInfos(typ)) do set[tierOf(meta)] = true end
        if not next(set) then set["No tier"] = true end
        for tier in pairs(set) do names[#names + 1] = tier end
        table.sort(names)
        shownTiers = names
        for i, tier in ipairs(names) do
            local c = choice(typ, tier)
            local row = make("Frame", { Size = UDim2.new(1, 0, 0, 32), LayoutOrder = i, BackgroundTransparency = 1, BorderSizePixel = 0 }, tierList)
            local toggle = button("", row, UDim2.new(1, -20, 0, 32), C.card, C.text)
            toggle.Position = UDim2.new(0, 10, 0, 0)
            local function paint()
                toggle.Text = (c.on and "ON   " or "OFF  ") .. tier
                toggle.TextColor3 = c.on and C.good or C.sub
            end
            paint()
            toggle.MouseButton1Click:Connect(function()
                c.on = not c.on
                paint()
                saveSettings()
            end)
        end
    end

    typeBtn.MouseButton1Click:Connect(function()
        if scanning then return end
        S.smallType = types[(table.find(types, S.smallType) or 0) % #types + 1]
        saveSettings()
        drawTiers()
    end)
    local function readBoxes()
        S.smallQty = qtyBox.Text
        for i, boxes in ipairs(bandBoxes) do
            local new = { min = boxes.min.Text, max = boxes.max.Text, pct = boxes.pct.Text }
            local old = S.bands[i]
            if old.min ~= new.min or old.max ~= new.max or old.pct ~= new.pct then
                Bridge.sent = {} -- look at this server's listings again with the new ranges
            end
            S.bands[i] = new
        end
        saveSettings()
    end
    local boxes = { qtyBox }
    for _, b in ipairs(bandBoxes) do
        table.insert(boxes, b.min)
        table.insert(boxes, b.max)
        table.insert(boxes, b.pct)
    end
    for _, box in ipairs(boxes) do
        box.FocusLost:Connect(readBoxes)
    end

    local function run(queueIt)
        if scanning then cancel = true return end
        readBoxes()
        local typ = S.smallType
        local bands, problem = parseBands(S.bands)
        if not bands then info.Text = problem return end
        local wanted, any = {}, false
        for _, tier in ipairs(shownTiers) do
            if choice(typ, tier).on then wanted[tier], any = true, true end
        end
        if not any then info.Text = "Step 3: turn at least one tier ON." return end
        local qty = math.clamp(math.floor(tonumber(S.smallQty) or 1), 1, 999)
        scanning, cancel = true, false
        local active = queueIt and queueBtn or tickBtn
        local idleText = active.Text
        active.Text = "Cancel"
        task.spawn(function()
            local ok, err = pcall(function()
                local pool = {}
                for _, c in ipairs(getCatalog()) do
                    if c.type == typ then pool[#pool + 1] = c end
                end
                table.sort(pool, function(a, b) return a.name < b.name end)
                local infos = itemInfos(typ)
                Bulk.clear()
                local added, updated, full, ticked, unknown, muted, note = 0, 0, 0, 0, 0, 0, ""
                for i, c in ipairs(pool) do
                    if cancel or not current() then note = " Cancelled early." break end
                    -- tier and mute are checked first so RAP is only read for items that can match
                    local inTier = wanted[tierOf(infos[c.name])]
                    if inTier and isMuted(typ, c.name) then
                        muted += 1
                    elseif inTier then
                        local rap = Rap.get(typ, c.name, 1)
                        if not rap then
                            unknown += 1
                            if Rap.stalledUntil > os.clock() then note = " RAP stopped answering, try again in 30 s." break end
                        elseif bandPct(bands, rap) then
                            local pct = bandPct(bands, rap)
                            if queueIt then
                                Bulk.clear()
                                Bulk.toggle(typ, c.name)
                                local a, u, f = Bulk.apply(S.items, nil, pct, qty)
                                added, updated, full = added + a, updated + u, full + f
                                Bulk.clear()
                            else
                                local _, capped = Bulk.toggle(typ, c.name)
                                if capped then note = (" Tick limit %d reached."):format(Config.MaxBulk) break end
                                ticked += 1
                            end
                        end
                    end
                    if i % 25 == 0 then
                        info.Text = ("Searching... %d of %d"):format(i, #pool)
                        task.wait()
                    end
                end
                if queueIt then
                    info.Text = ("Done: %d added, %d updated."):format(added, updated)
                        .. (full > 0 and (" %d did not fit (queue full)."):format(full) or "")
                else
                    info.Text = ("Done: %d ticked."):format(ticked)
                end
                if unknown > 0 then info.Text = info.Text .. (" %d had no RAP yet."):format(unknown) end
                if muted > 0 then info.Text = info.Text .. (" %d muted, skipped."):format(muted) end
                info.Text = info.Text .. note
                log(info.Text)
                saveSettings()
                RapWatch.save(true)
                ui.done(typ)
            end)
            if not ok then info.Text = "Search failed: " .. tostring(err) log(info.Text) end
            scanning = false
            active.Text = idleText
        end)
    end
    queueBtn.MouseButton1Click:Connect(function() run(true) end)
    tickBtn.MouseButton1Click:Connect(function() run(false) end)
    task.spawn(drawTiers) -- reads game data, so it must not block the rest of the window
end

-- Alerts page: RAP alerts waiting for Confirm or Mute, then the muted items.
local function buildAlertsPage(ui)
    local C, make, label, button = ui.C, ui.make, ui.label, ui.button
    local list = ui.scroller(ui.page, UDim2.new(0, 10, 0, 62), UDim2.new(1, -20, 1, -72))
    local function setting(title, x, key)
        local t = label(ui.page, title, 11, C.sub, Enum.Font.GothamMedium)
        t.Position, t.Size = UDim2.new(x, 10, 0, 6), UDim2.new(0.5, -16, 0, 14)
        local box = ui.inputBox(ui.page, title, UDim2.new(x, 10, 0, 22), UDim2.new(0.5, -16, 0, 30))
        box.Text = tostring(S[key])
        box.FocusLost:Connect(function()
            local n = tonumber((box.Text:gsub("%%", "")))
            if n and n >= 0 and n < 10000 then S[key] = n end
            box.Text = tostring(S[key])
            saveSettings()
        end)
    end
    setting("Warn if RAP moves % (0 = off)", 0, "alertPct")
    setting("Protect if RAP jumps % (0 = off)", 0.5, "protectPct")
    local render
    local function card(order, title, sub, color)
        local f = make("Frame", { Size = UDim2.new(1, 0, 0, 48), LayoutOrder = order, BackgroundColor3 = C.card, BorderSizePixel = 0 }, list)
        ui.round(f, 10)
        local t = label(f, title, 13, color, Enum.Font.GothamBold)
        t.Position, t.Size = UDim2.new(0, 10, 0, 6), UDim2.new(1, -170, 0, 18)
        local d = label(f, sub, 11, C.sub)
        d.Position, d.Size = UDim2.new(0, 10, 0, 26), UDim2.new(1, -170, 0, 14)
        return f
    end
    local function action(f, text, fromRight, width, fn)
        local b = button(text, f, UDim2.fromOffset(width, 30), C.surface, C.text)
        b.Position = UDim2.new(1, -fromRight, 0.5, -15)
        b.MouseButton1Click:Connect(function()
            fn()
            render()
            ui.changed()
        end)
    end
    render = function()
        Alerts.changed = false
        ui.clear(list)
        local alerts = Alerts.list()
        ui.tab.Text = #alerts > 0 and ("Alerts (%d)"):format(#alerts) or "Alerts"
        local order = 0
        for _, a in ipairs(alerts) do
            if order >= 50 then break end
            order += 1
            local _, held = RapWatch.safe(a.type, a.name, a.to)
            local f = card(order, displayName(a.type, a.name), ("%s -> %s%s"):format(tostring(a.from), tostring(a.to),
                held and "  |  PROTECTED" or ""), held and C.warn or C.text)
            action(f, "Confirm", 154, 80, function() Alerts.confirm(a) end)
            action(f, "Mute", 66, 56, function() Alerts.mute(a.type, a.name) end)
        end
        local keys = {}
        for key in pairs(S.muted) do keys[#keys + 1] = key end
        table.sort(keys)
        for i, key in ipairs(keys) do
            if i > 50 then break end
            local typ, name = key:match("^(.-)|(.*)$")
            if typ then
                order += 1
                local f = card(order, displayName(typ, name), "Muted " .. typ, C.sub)
                action(f, "Unmute", 90, 80, function()
                    S.muted[key] = nil
                    saveSettings()
                end)
            end
        end
        if order == 0 then
            local t = label(list, "No alerts and nothing muted.", 13, C.sub)
            t.Size = UDim2.new(1, 0, 0, 40)
        end
    end
    return render
end

-- Config page builder. Lives outside buildGui on purpose: buildGui is close to Luau's 200 locals per function.
local function buildConfigPage(ui)
    local C, make, round, stroke, pad = ui.C, ui.make, ui.round, ui.stroke, ui.pad
    local label, button, inputBox, notify = ui.label, ui.button, ui.inputBox, ui.notify

    local scroll = make("ScrollingFrame", {
        Position = UDim2.new(0, 10, 0, 10), Size = UDim2.new(1, -20, 1, -20), BackgroundTransparency = 1, BorderSizePixel = 0,
        ScrollBarThickness = 2, ScrollBarImageColor3 = C.accent, ScrollBarImageTransparency = 0.25, CanvasSize = UDim2.new(),
        AutomaticCanvasSize = Enum.AutomaticSize.Y, ScrollingDirection = Enum.ScrollingDirection.Y,
    }, ui.page)
    make("UIListLayout", { Padding = UDim.new(0, 8), SortOrder = Enum.SortOrder.LayoutOrder }, scroll)
    pad(scroll, 0, 0, 6, 0)

    local function card(order, height)
        local row = make("Frame", {
            Size = UDim2.new(1, 0, 0, height), LayoutOrder = order, BackgroundColor3 = C.card,
            BackgroundTransparency = 0.15, BorderSizePixel = 0,
        }, scroll)
        round(row, 12)
        stroke(row, C.line, 1, 0.6)
        return row
    end
    local function head(row, title, sub)
        local t = label(row, title, 14, C.text, Enum.Font.GothamBold)
        t.Position, t.Size = UDim2.new(0, 14, 0, 9), UDim2.new(1, -28, 0, 18)
        local s = label(row, sub, 11, C.sub)
        s.Position, s.Size = UDim2.new(0, 14, 0, 29), UDim2.new(1, -28, 0, 16)
    end
    local function buttonRow(parentCard, y)
        local r = make("Frame", { Position = UDim2.new(0, 14, 0, y), Size = UDim2.new(1, -28, 0, 32), BackgroundTransparency = 1 }, parentCard)
        make("UIListLayout", { FillDirection = Enum.FillDirection.Horizontal, Padding = UDim.new(0, 8) }, r)
        return r
    end

    local discordScroll = make("ScrollingFrame", {
        Position = UDim2.new(0, 10, 0, 10), Size = UDim2.new(1, -20, 1, -20), BackgroundTransparency = 1, BorderSizePixel = 0,
        ScrollBarThickness = 2, ScrollBarImageColor3 = C.accent, CanvasSize = UDim2.new(),
        AutomaticCanvasSize = Enum.AutomaticSize.Y, ScrollingDirection = Enum.ScrollingDirection.Y,
    }, ui.discordPage)
    make("UIListLayout", { Padding = UDim.new(0, 8), SortOrder = Enum.SortOrder.LayoutOrder }, discordScroll)
    pad(discordScroll, 0, 0, 6, 0)

    -- Export -----------------------------------------------------------------------
    local exportCard = card(1, 122)
    head(exportCard, "Share your setup", "Queue, max prices, quantities and hop settings as one code")
    local exportInfo = label(exportCard, "Nothing exported yet.", 11, C.mute)
    exportInfo.Position, exportInfo.Size = UDim2.new(0, 14, 0, 50), UDim2.new(1, -28, 0, 16)
    local exportRow = buttonRow(exportCard, 74)
    local copyBtn = button("Copy code", exportRow, UDim2.new(0.5, -4, 1, 0), C.accent, C.onAccent)
    copyBtn.Font = Enum.Font.GothamBold
    local saveBtn = button("Save to file", exportRow, UDim2.new(0.5, -4, 1, 0), C.card, C.text)

    local function buildCode()
        local ok, code = pcall(Share.encode, S)
        if not ok or type(code) ~= "string" then
            notify("Could not build the config code", "bad")
            return nil
        end
        exportInfo.Text = ("%d item(s)  |  code is %d characters"):format(#S.items, #code)
        exportInfo.TextColor3 = C.sub
        return code
    end

    copyBtn.MouseButton1Click:Connect(function()
        local clip = setclipboard or toclipboard
        if not clip then notify("Executor has no setclipboard, use Save to file", "bad") return end
        local code = buildCode()
        if not code then return end
        if pcall(clip, code) then notify("Config code copied", "good") else notify("Copy failed, use Save to file", "bad") end
    end)

    saveBtn.MouseButton1Click:Connect(function()
        if not writefile then notify("Executor has no writefile", "bad") return end
        local code = buildCode()
        if not code then return end
        if pcall(writefile, Config.ExportFile, code) then
            notify("Saved to " .. Config.ExportFile, "good")
        else
            notify("Could not write " .. Config.ExportFile, "bad")
        end
    end)

    -- Import -----------------------------------------------------------------------
    local importCard = card(2, 244)
    head(importCard, "Import a setup", "Paste a code someone shared with you, check the preview, then import")
    local box = inputBox(importCard, "paste config code here...", UDim2.new(0, 14, 0, 52), UDim2.new(1, -28, 0, 72))
    box.MultiLine, box.TextWrapped, box.TextYAlignment = true, true, Enum.TextYAlignment.Top
    box.Font, box.TextSize = Enum.Font.Code, 11
    local boxPad = box:FindFirstChildOfClass("UIPadding")
    if boxPad then boxPad.PaddingTop, boxPad.PaddingBottom = UDim.new(0, 6), UDim.new(0, 6) end

    local preview = label(importCard, "", 11, C.sub)
    preview.Position, preview.Size = UDim2.new(0, 14, 0, 130), UDim2.new(1, -28, 0, 32)
    preview.TextWrapped, preview.TextTruncate, preview.TextYAlignment = true, Enum.TextTruncate.None, Enum.TextYAlignment.Top

    local importRow = buttonRow(importCard, 168)
    local replaceBtn = button("Replace my queue", importRow, UDim2.new(0.5, -4, 1, 0), C.accent, C.onAccent)
    replaceBtn.Font = Enum.Font.GothamBold
    local mergeBtn = button("Merge into queue", importRow, UDim2.new(0.5, -4, 1, 0), C.card, C.text)
    local fileRow = buttonRow(importCard, 204)
    local fileBtn = button("Load code from file", fileRow, UDim2.new(1, 0, 1, 0), C.card, C.text)

    -- A code loaded from the file is kept here, not in the box: big codes may not fit in a TextBox.
    local fileCode
    local MARK = "[code loaded from " .. Config.ImportFile .. "]"
    local function activeCode()
        if fileCode and box.Text == MARK then return fileCode end
        return box.Text
    end

    local function refreshPreview()
        local text = activeCode()
        if text:gsub("%s", "") == "" then
            preview.Text, preview.TextColor3 = "", C.sub
            return
        end
        local parsed, err = Share.decode(text)
        if not parsed then
            preview.Text, preview.TextColor3 = err, C.bad
        else
            preview.Text, preview.TextColor3 = Share.describe(parsed), C.good
        end
    end
    box:GetPropertyChangedSignal("Text"):Connect(function()
        if box.Text ~= MARK then fileCode = nil end
        refreshPreview()
    end)

    fileBtn.MouseButton1Click:Connect(function()
        if not (isfile and readfile) then notify("Executor has no readfile", "bad") return end
        if not isfile(Config.ImportFile) then notify(Config.ImportFile .. " not found in the workspace folder", "warn") return end
        local ok, data = pcall(readfile, Config.ImportFile)
        if not ok or type(data) ~= "string" then notify("Could not read " .. Config.ImportFile, "bad") return end
        fileCode = data
        box.Text = MARK
        refreshPreview()
    end)

    local function doImport(merge)
        local parsed, err = Share.decode(activeCode())
        if not parsed then notify(err, "bad") return false end
        local added, skipped = Share.apply(parsed, merge)
        ui.afterImport()
        local msg = merge and ("Merged: %d new item(s)"):format(added) or ("Queue replaced: %d item(s), hop settings applied"):format(added)
        if skipped > 0 then msg = msg .. (" (%d skipped: queue limit %d)"):format(skipped, Config.MaxQueueItems) end
        notify(msg, skipped > 0 and "warn" or "good")
        return true
    end

    local replaceArmed = false
    replaceBtn.MouseButton1Click:Connect(function()
        if #S.items > 0 and not replaceArmed then -- replacing wipes the current queue: ask once
            if not Share.decode(activeCode()) then doImport(false) return end -- shows the reason
            replaceArmed = true
            replaceBtn.Text = "Sure? click again"
            task.delay(3, function()
                replaceArmed = false
                if replaceBtn.Parent then replaceBtn.Text = "Replace my queue" end
            end)
            return
        end
        replaceArmed = false
        replaceBtn.Text = "Replace my queue"
        doImport(false)
    end)
    mergeBtn.MouseButton1Click:Connect(function() doImport(true) end)

    -- Notes ------------------------------------------------------------------------
    -- Discord ----------------------------------------------------------------------
    local hookCard = card(3, 160)
    hookCard.Parent = discordScroll
    head(hookCard, "Discord alerts", "Paste a webhook URL to get buys and RAP warnings in Discord")
    local hookBox = inputBox(hookCard, "Webhook URL", UDim2.new(0, 14, 0, 52), UDim2.new(1, -28, 0, 30))
    local hookState = label(hookCard, "", 11, C.sub)
    hookState.Position, hookState.Size = UDim2.new(0, 14, 0, 88), UDim2.new(1, -28, 0, 16)
    local function showState()
        hookState.Text = S.webhook ~= "" and "Webhook saved (hidden)" or "No webhook set"
    end
    showState()
    local hookRow = buttonRow(hookCard, 112)
    local saveHook = button("Save and test", hookRow, UDim2.new(0.5, -4, 1, 0), C.accent, C.onAccent)
    local removeHook = button("Remove", hookRow, UDim2.new(0.5, -4, 1, 0), C.card, C.text)
    saveHook.MouseButton1Click:Connect(function()
        local url = hookBox.Text:match("^%s*(.-)%s*$")
        if url ~= "" then
            if not Discord.valid(url) then notify("That is not a Discord webhook URL", "bad") return end
            S.webhook = url
            saveSettings()
            hookBox.Text = ""
            showState()
        end
        if Discord.send("autobuy test message") then
            notify("Test sent, check your Discord channel", "good")
        else
            notify("Nothing sent: no webhook, or your executor has no request()", "bad")
        end
    end)
    removeHook.MouseButton1Click:Connect(function()
        S.webhook = ""
        Discord.queue = {}
        saveSettings()
        hookBox.Text = ""
        showState()
    end)

    -- Discord bot ------------------------------------------------------------------
    local botCard = card(2, 182)
    botCard.Parent = discordScroll
    head(botCard, "Discord bot", "Address and key of your bot.py, for commands and under-RAP posts")
    local urlBox = inputBox(botCard, "Bot URL (https://...)", UDim2.new(0, 14, 0, 52), UDim2.new(1, -28, 0, 30))
    urlBox.Text = S.botUrl
    local keyBox = inputBox(botCard, "Bridge key (hidden after saving)", UDim2.new(0, 14, 0, 90), UDim2.new(1, -28, 0, 30))
    local botRow = buttonRow(botCard, 134)
    local saveBot = button("Save", botRow, UDim2.new(0.5, -4, 1, 0), C.accent, C.onAccent)
    local offBot = button("Disconnect", botRow, UDim2.new(0.5, -4, 1, 0), C.card, C.text)
    local snipeCard = card(1, 96)
    snipeCard.Parent = discordScroll
    head(snipeCard, "Snipe mode", "Hops and posts deals to Discord. Never buys. Press START after.")
    local snipeRow = buttonRow(snipeCard, 54)
    local snipeBtn = button(S.snipe and "Snipe: ON" or "Snipe: off", snipeRow, UDim2.new(1, 0, 1, 0), C.accent, C.onAccent)
    snipeBtn.MouseButton1Click:Connect(function()
        if not Bridge.setSnipe then return end
        if not S.snipe and not Bridge.enabled() then notify("Save the bot URL and key first", "bad") return end
        Bridge.setSnipe(not S.snipe)
        snipeBtn.Text = S.snipe and "Snipe: ON" or "Snipe: off"
        notify(S.snipe and "Snipe mode on: press START" or "Snipe mode off", "good")
    end)
    saveBot.MouseButton1Click:Connect(function()
        local url = urlBox.Text:match("^%s*(.-)%s*$")
        local key = keyBox.Text:match("^%s*(.-)%s*$")
        if not Bridge.valid(url) then notify("Bot URL must be https://, or a local network address with a port", "bad") return end
        if key == "" and S.botKey == "" then notify("Enter the bridge key", "bad") return end
        S.botUrl = url
        if key ~= "" then S.botKey = key end
        keyBox.Text = ""
        saveSettings()
        notify("Saved. Type !status in Discord to check", "good")
    end)
    offBot.MouseButton1Click:Connect(function()
        S.botUrl, S.botKey, urlBox.Text, keyBox.Text = "", "", "", ""
        Bridge.outbox = {}
        saveSettings()
    end)

    local notes = card(5, 92)
    local t = label(notes, "", 11, C.sub)
    t.Position, t.Size = UDim2.new(0, 14, 0, 8), UDim2.new(1, -28, 1, -16)
    t.TextWrapped, t.TextTruncate, t.TextYAlignment = true, Enum.TextTruncate.None, Enum.TextYAlignment.Top
    t.Text = ("In the code: queue, max prices, quantities, auto-hop, stay time, hop start and lowest size. "
        .. "Not in it: window position, run state, progress, auto-run. Imported items start with nothing bought.\n"
        .. "File route: Save to file writes %s; to import from a file, put the code in %s and press Load code from file."):format(
        Config.ExportFile, Config.ImportFile)
end

-- The whole GUI + scan/buy/main loop lives in its own function: Luau allows 200 locals per
-- function, and logic + GUI together exceeded that in one chunk.
-- Themes ------------------------------------------------------------------------------------
-- Every colour in the window goes through T(r, g, b), where r, g, b is the Cat Cafe colour.
-- Cat Cafe returns it unchanged; other themes rebuild it from a few role colours.
local Themes = { tables = {}, list = {
    -- name, background, panel, line, accent, second accent, text, muted text, particle style
    { "Cat Cafe", particle = "paws" },
    { "Neon Tokyo", { 12, 6, 28 }, { 30, 14, 58 }, { 98, 44, 160 }, { 255, 46, 190 }, { 0, 240, 255 }, { 240, 232, 255 }, { 168, 148, 214 }, particle = "rain" },
    { "Deep Ocean", { 3, 18, 32 }, { 8, 40, 64 }, { 24, 90, 126 }, { 0, 200, 210 }, { 130, 160, 255 }, { 224, 247, 255 }, { 130, 176, 198 }, particle = "bubbles" },
    { "Blood Moon", { 14, 3, 6 }, { 38, 8, 14 }, { 104, 22, 30 }, { 230, 36, 52 }, { 255, 140, 60 }, { 255, 230, 226 }, { 186, 132, 132 }, particle = "embers" },
    { "Aurora", { 6, 10, 30 }, { 16, 28, 58 }, { 46, 86, 122 }, { 92, 255, 190 }, { 186, 120, 255 }, { 232, 244, 255 }, { 146, 170, 206 }, particle = "ribbons" },
    { "Synthwave", { 26, 8, 44 }, { 52, 18, 76 }, { 122, 50, 140 }, { 255, 128, 60 }, { 255, 70, 160 }, { 255, 238, 250 }, { 206, 158, 204 }, particle = "scanlines" },
    { "Matrix", { 0, 8, 2 }, { 2, 24, 8 }, { 10, 82, 30 }, { 40, 255, 80 }, { 170, 255, 120 }, { 208, 255, 214 }, { 96, 176, 110 }, particle = "code" },
    { "Sakura Night", { 22, 12, 30 }, { 46, 26, 56 }, { 104, 66, 112 }, { 255, 150, 200 }, { 190, 170, 255 }, { 255, 240, 248 }, { 198, 164, 194 }, particle = "petals" },
    { "Gold Vault", { 12, 10, 6 }, { 34, 28, 14 }, { 102, 82, 32 }, { 255, 200, 52 }, { 255, 236, 150 }, { 255, 247, 226 }, { 184, 164, 116 }, particle = "coins" },
    { "Frostbite", { 10, 18, 30 }, { 28, 46, 68 }, { 82, 126, 164 }, { 150, 220, 255 }, { 214, 240, 255 }, { 240, 250, 255 }, { 156, 190, 214 }, particle = "snow" },
} }
-- Cat Cafe colour -> { role, role, mix }. Roles: 1 background, 2 panel, 3 line, 4 accent, 5 accent2, 6 text, 7 muted
local RECIPE = {
    ["27,19,24"] = { 1, 1, 0 }, ["39,27,33"] = { 1, 2, 0.45 }, ["53,37,44"] = { 2, 2, 0 }, ["72,50,58"] = { 2, 3, 0.35 },
    ["112,80,88"] = { 3, 3, 0 }, ["255,163,128"] = { 4, 4, 0 }, ["255,214,165"] = { 5, 5, 0 }, ["104,54,58"] = { 2, 4, 0.3 },
    ["255,243,232"] = { 6, 6, 0 }, ["199,169,166"] = { 7, 7, 0 }, ["146,116,118"] = { 7, 1, 0.3 }, ["168,226,170"] = { 4, 6, 0.4 },
    ["48,32,40"] = { 2, 1, 0.3 }, ["22,15,20"] = { 1, 1, 0 }, ["232,160,140"] = { 4, 5, 0.3 }, ["84,54,66"] = { 3, 2, 0.4 },
    ["255,190,120"] = { 4, 5, 0.6 }, ["255,205,150"] = { 5, 4, 0.2 }, ["78,44,46"] = { 2, 4, 0.22 }, ["52,68,44"] = { 2, 4, 0.18 },
    ["62,34,40"] = { 1, 4, 0.22 }, ["214,106,92"] = { 1, 4, 0.7 }, ["42,29,36"] = { 2, 1, 0.45 }, ["24,17,22"] = { 1, 2, 0.1 },
    ["140,72,70"] = { 1, 4, 0.45 }, ["255,236,208"] = { 6, 5, 0.4 }, ["78,30,40"] = { 1, 4, 0.25 }, ["46,70,48"] = { 2, 4, 0.2 },
    ["196,96,88"] = { 1, 4, 0.62 }, ["130,170,100"] = { 4, 5, 0.5 }, ["45,22,24"] = { 1, 1, 0 },
}
function Themes.index(name)
    for i, t in ipairs(Themes.list) do
        if t[1] == name then return i end
    end
    return 1
end
-- base key -> { r, g, b } for one theme, every entry different so it can be swapped back later
function Themes.palette(i)
    local theme, out, used = Themes.list[i], {}, {}
    local keys = {}
    for k in pairs(RECIPE) do keys[#keys + 1] = k end
    table.sort(keys)
    for _, k in ipairs(keys) do
        local c
        if i == 1 then
            local r, g, b = k:match("(%d+),(%d+),(%d+)")
            c = { tonumber(r), tonumber(g), tonumber(b) }
        else
            local x = RECIPE[k]
            local a, b = theme[x[1] + 1], theme[x[2] + 1]
            c = {}
            for n = 1, 3 do c[n] = math.floor(a[n] + (b[n] - a[n]) * x[3] + 0.5) end
        end
        while used[c[1] * 65536 + c[2] * 256 + c[3]] do c[3] = c[3] < 255 and c[3] + 1 or 0 end
        used[c[1] * 65536 + c[2] * 256 + c[3]] = true
        out[k] = c
    end
    return out
end
function Themes.load(name)
    Themes.current = Themes.index(name)
    Themes.colors = Themes.palette(Themes.current)
end
local function T(r, g, b)
    if not Themes.colors then Themes.load(S.theme) end
    local c = Themes.colors[r .. "," .. g .. "," .. b]
    if c then return Color3.fromRGB(c[1], c[2], c[3]) end
    return Color3.fromRGB(r, g, b)
end
local function hex(c) return math.floor(c.R * 255 + 0.5) * 65536 + math.floor(c.G * 255 + 0.5) * 256 + math.floor(c.B * 255 + 0.5) end
-- switches a window that is already on screen
function Themes.apply(name, root, buttons)
    local old = Themes.colors
    Themes.load(name)
    local map = {}
    for k, c in pairs(old) do
        local n = Themes.colors[k]
        map[c[1] * 65536 + c[2] * 256 + c[3]] = Color3.fromRGB(n[1], n[2], n[3])
    end
    local function swap(c) return c and map[hex(c)] or c end
    for _, inst in ipairs(root:GetDescendants()) do
        if inst:IsA("GuiObject") then
            inst.BackgroundColor3 = swap(inst.BackgroundColor3)
            if inst:IsA("TextLabel") or inst:IsA("TextButton") or inst:IsA("TextBox") then inst.TextColor3 = swap(inst.TextColor3) end
            if inst:IsA("TextBox") then inst.PlaceholderColor3 = swap(inst.PlaceholderColor3) end
            if inst:IsA("ScrollingFrame") then inst.ScrollBarImageColor3 = swap(inst.ScrollBarImageColor3) end
        elseif inst:IsA("UIStroke") then
            inst.Color = swap(inst.Color)
        elseif inst:IsA("UIGradient") and inst.Color then
            local points = {}
            for _, p in ipairs(inst.Color.Keypoints) do points[#points + 1] = ColorSequenceKeypoint.new(p.Time, swap(p.Value)) end
            inst.Color = ColorSequence.new(points)
        end
    end
    local tables = { Themes.sniper }
    for _, t in ipairs(Themes.tables) do tables[#tables + 1] = t end
    for _, t in pairs(tables) do
        for k, v in pairs(t) do t[k] = swap(v) end
    end
    for _, rec in pairs(buttons) do
        rec.base = swap(rec.base)
        rec.hover = rec.base:Lerp(Color3.new(1, 1, 1), 0.1)
    end
end
-- drifting header decorations: { width, height, corner, rotation, drift x, drift y, spin }
local STYLES = {
    rain = { 2, 12, 1, 18, -6, 18, 0 }, bubbles = { 9, 9, 5, 0, 4, -20, 0 }, embers = { 4, 4, 1, 45, 10, -18, 180 },
    ribbons = { 34, 3, 2, -12, 22, 5, 14 }, scanlines = { 46, 2, 1, 0, -30, 0, 0 }, code = { 6, 9, 1, 0, 0, 20, 0 },
    petals = { 9, 6, 3, 30, 14, 16, 140 }, coins = { 8, 8, 4, 0, 0, -10, 360 }, snow = { 5, 5, 3, 0, -12, 18, 0 },
}
function Themes.dress(header, make, round, color, TweenService)
    for _, c in ipairs(header:GetChildren()) do
        if c.Name == "Decor" then c:Destroy() end
    end
    local style = Themes.list[Themes.current].particle
    for i = 1, style == "paws" and 5 or 9 do
        local d = make("Frame", { Name = "Decor", Position = UDim2.new(0.24 + i * (style == "paws" and 0.09 or 0.048), 0, 0, 6 + (i * 17) % 28),
            Size = UDim2.fromOffset(12, 12), BackgroundTransparency = 1, BorderSizePixel = 0 }, header)
        local function bit(x, y, w, h, corner)
            local f = make("Frame", { Position = UDim2.fromOffset(x, y), Size = UDim2.fromOffset(w, h), BackgroundColor3 = color, BackgroundTransparency = 0.8, BorderSizePixel = 0 }, d)
            round(f, corner)
            TweenService:Create(f, TweenInfo.new(1.2 + (i % 4) * 0.3, Enum.EasingStyle.Sine, Enum.EasingDirection.InOut, -1, true, i * 0.2), { BackgroundTransparency = 0.3 }):Play()
            return f
        end
        if style == "paws" then
            for _, b in ipairs({ { 3, 5, 6 }, { 0, 2, 3 }, { 3, 0, 3 }, { 7, 0, 3 }, { 10, 2, 3 } }) do bit(b[1], b[2], b[3], b[3], math.ceil(b[3] / 2)) end
        else
            local s = STYLES[style]
            d.Size = UDim2.fromOffset(s[1], s[2])
            d.Rotation = s[4]
            bit(0, 0, s[1], s[2], s[3])
            TweenService:Create(d, TweenInfo.new(1.8 + (i % 5) * 0.35, Enum.EasingStyle.Sine, Enum.EasingDirection.InOut, -1, true),
                { Position = d.Position + UDim2.fromOffset(s[5], s[6]), Rotation = s[4] + s[7] }):Play()
        end
    end
end

-- Booth sniper, drawn inside the Booth page. Returns holding(): true while an armed target is in this server.
local function runBoothSniper(host, W, H)
local outerCurrent = current
-- boothsnipe.lua : pick a player, tick items from their booth, buy them as soon as they are listed again.
-- Separate from autobuy.lua (own GUI, own save file). Buys through BoothController.PurchaseListing, same as autobuy.lua.

local Config = {
    SaveFile = "boothsnipe.json",
    ToggleKey = Enum.KeyCode.RightControl, -- show / hide (autobuy.lua uses RightShift)
    ReplionTimeout = 8,
    MaxBuyRetries = 4,   -- failed tries on one listing before it is skipped
    RetryDelay = 0.5,    -- seconds before a failed listing is tried again
}

local Players = game:GetService("Players")
local HttpService = game:GetService("HttpService")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local UserInputService = game:GetService("UserInputService")

local env = (getgenv and getgenv()) or _G
local runId = tostring(os.clock()) .. "-" .. tostring(math.random(1, 1000000))
env.WrenchBoothSnipeRun = runId -- a newer copy takes over, this one stops
local alive = true
local function current() return alive and env.WrenchBoothSnipeRun == runId and outerCurrent() end

-- Save data -------------------------------------------------------------------
-- S.users[tostring(userId)] = { name, armed, items = { ["Type|Name"] = {type, name, price, count, on, max, qty} } }
local S = { users = {} }
local canSave = true
if isfile and readfile and isfile(Config.SaveFile) then
    local ok, d = pcall(function() return HttpService:JSONDecode(readfile(Config.SaveFile)) end)
    if ok and type(d) == "table" and type(d.users) == "table" then
        S = d
    else
        canSave = false -- never overwrite a file we could not read
        warn("[boothsnipe] " .. Config.SaveFile .. " is unreadable, changes will not be saved")
    end
end
local function save()
    if not (canSave and writefile) then return end
    pcall(function() writefile(Config.SaveFile, HttpService:JSONEncode(S)) end)
end

-- Game data -------------------------------------------------------------------
local boothRep, invRep
local waits = {}
local function waitReplion(name, timeout) -- own thread + deadline, a pending wait is reused
    local w = waits[name]
    if not w then
        w = { done = false }
        waits[name] = w
        task.spawn(function()
            local ok, rep = pcall(function()
                return require(ReplicatedStorage.Packages.Replion).Client:WaitReplion(name)
            end)
            if ok then w.rep = rep end
            w.done = true
        end)
    end
    local t0 = os.clock()
    while not w.done and os.clock() - t0 < timeout do task.wait(0.1) end
    if w.done and not w.rep then waits[name] = nil end
    return w.rep
end

local function boothData()
    boothRep = boothRep or waitReplion("BoothListings", Config.ReplionTimeout)
    local data = boothRep and (boothRep.Data or boothRep._data)
    return type(data) == "table" and data or nil
end

local function getTokens()
    invRep = invRep or waitReplion("Inventory", 3)
    if not invRep then return nil end
    local ok, v = pcall(function() return invRep:Get("Tokens") end)
    return ok and type(v) == "number" and v or nil
end

local function controller()
    local ok, api = pcall(function() return require(ReplicatedStorage.Controllers.Booth.BoothController) end)
    if ok and type(api) == "table" and type(api.PurchaseListing) == "function" then return api end
    return nil
end

-- One player's booth. Same field checks as autobuy.lua collectListings.
local function listingsOf(data, userId)
    local out = {}
    local booth = data[tostring(userId)] or data[userId]
    if type(booth) ~= "table" then return out end
    for id, l in pairs(booth) do
        if type(id) == "string" and type(l) == "table" then
            local name = l.ItemName or (type(l.Item) == "table" and l.Item.Name)
            local price, amount = l.Price, l.Amount
            if type(l.Type) == "string" and type(name) == "string"
                and type(price) == "number" and price == price and price > 0
                and (amount == nil or amount == 1) then
                out[#out + 1] = { id = id, type = l.Type, name = name, price = price }
            end
        end
    end
    table.sort(out, function(a, b)
        if a.price ~= b.price then return a.price > b.price end
        return a.id < b.id
    end)
    return out
end

local emoteTitles
local function displayName(typ, name)
    if typ ~= "Emote" then return name end
    if not emoteTitles then
        local ok, map = pcall(function() return require(ReplicatedStorage.Shared.EmoteIds).IdsToEmotes end)
        if ok and type(map) == "table" then emoteTitles = map end
    end
    local t = emoteTitles and emoteTitles[name]
    return type(t) == "string" and t ~= "" and t or name
end

-- Remember what a booth shows, so it can be ticked and bought after they unclaim / rejoin.
local function remember(userId, userName, listings)
    if #listings == 0 then return false end
    local u = S.users[tostring(userId)]
    if not u then
        u = { name = userName, armed = false, items = {} }
        S.users[tostring(userId)] = u
    end
    u.name = userName
    local seen = {}
    for _, l in ipairs(listings) do
        local key = l.type .. "|" .. l.name
        local s = seen[key]
        if not s then
            seen[key] = { type = l.type, name = l.name, price = l.price, count = 1 }
        else
            s.count += 1
            s.price = math.min(s.price, l.price)
        end
    end
    local changed = false
    for key, s in pairs(seen) do
        local it = u.items[key]
        if not it then
            u.items[key] = { type = s.type, name = s.name, price = s.price, count = s.count, on = false }
            changed = true
        elseif it.price ~= s.price or it.count ~= s.count then
            it.price, it.count = s.price, s.count -- the max you set is never touched
            changed = true
        end
    end
    if changed then save() end
    return changed
end

local function setTicked(it, on)
    it.on = on
    if on then
        it.max = it.max or it.price
        if not it.qty or it.qty < 1 then it.qty = it.count end
    else
        it.max, it.qty = nil, nil
    end
end

-- autobuy.lua's saved bot URL, key and Token floor (read only)
local function autobuySettings()
    if not (isfile and readfile) then return {} end
    local lp = Players.LocalPlayer
    for _, path in ipairs({ "autobuy_settings_" .. tostring(lp.UserId) .. ".json", "autobuy_settings.json" }) do
        if isfile(path) then
            local ok, d = pcall(function() return HttpService:JSONDecode(readfile(path)) end)
            if ok and type(d) == "table" then return d end
        end
    end
    return {}
end

local function ping(text)
    local http = request or http_request or (syn and syn.request) or (http and http.request)
    local d = autobuySettings()
    if not (http and type(d.botUrl) == "string" and d.botUrl ~= "" and type(d.botKey) == "string") then return end
    task.spawn(function()
        pcall(function()
            http({ Url = (d.botUrl:gsub("/$", "")) .. "/note", Method = "POST",
                Headers = { ["Content-Type"] = "application/json", ["X-Key"] = d.botKey },
                Body = HttpService:JSONEncode({ device = Players.LocalPlayer.Name, text = text }) })
        end)
    end)
end

-- Buying ----------------------------------------------------------------------
local status = "Pick a player"
local skip, fails, nextTry = {}, {}, {}
local dirty = true -- GUI needs a redraw
local function resetTries() skip, fails, nextTry = {}, {}, {} end

local function say(text)
    status = text
    print("[boothsnipe] " .. text)
end

local function buyFrom(userId, u, data)
    local owner = Players:GetPlayerByUserId(userId)
    if not owner then return end
    for _, l in ipairs(listingsOf(data, userId)) do
        if not (current() and u.armed) then return end
        local it = u.items[l.type .. "|" .. l.name]
        local ticked = it and it.on and it.qty and it.qty > 0 and it.max and l.price <= it.max
        local anyRule = u.anyMax and u.anyMax > 0 and l.price <= u.anyMax
        if (ticked or anyRule)
            and not skip[l.id] and os.clock() >= (nextTry[l.id] or 0) then
            local shown = displayName(l.type, l.name)
            local tokens = getTokens()
            local floor = tonumber(autobuySettings().floor) or 0
            local api = controller()
            if not api then
                status = "Booth controller not loaded yet"
            elseif tokens and l.price > tokens - floor then
                status = ("%s costs %s, you have %s"):format(shown, tostring(l.price), tostring(tokens))
            else
                local ok, a, b = pcall(function() return api:PurchaseListing(owner, l.id) end)
                if ok and a then
                    skip[l.id] = true
                    say(("Bought %s for %s from %s"):format(shown, tostring(l.price), u.name))
                    ping(status)
                    if ticked then
                        it.qty -= 1
                        if it.qty <= 0 then setTicked(it, false) end
                    end
                    save()
                    dirty = true
                else
                    fails[l.id] = (fails[l.id] or 0) + 1
                    nextTry[l.id] = os.clock() + Config.RetryDelay
                    if fails[l.id] >= Config.MaxBuyRetries then skip[l.id] = true end
                    say(("Buy failed (%d/%d) %s: %s"):format(fails[l.id], Config.MaxBuyRetries, shown, tostring(ok and b or a)))
                end
            end
        end
    end
end

-- One pass over every armed player. Runs every frame so a new booth is seen at once.
local function buyTick()
    local data
    for key, u in pairs(S.users) do
        if u.armed then
            data = data or boothData()
            if not data then status = "No booth data in this server"; return end
            buyFrom(tonumber(key), u, data)
        end
    end
end

-- GUI -------------------------------------------------------------------------
local C = {
    bg = T(27, 19, 24), card = T(53, 37, 44), accent = T(196, 96, 88),
    text = T(255, 243, 232), sub = T(199, 169, 166), good = T(130, 170, 100),
}
Themes.sniper = C

local function make(class, props, parent)
    local inst = Instance.new(class)
    for k, v in pairs(props) do inst[k] = v end
    if parent then inst.Parent = parent end
    return inst
end
local function round(inst) make("UICorner", { CornerRadius = UDim.new(0, 8) }, inst) end
local function label(parent, text, pos, size, color, textSize)
    return make("TextLabel", { BackgroundTransparency = 1, Text = text, Position = pos, Size = size,
        TextColor3 = color or C.text, TextSize = textSize or 13, Font = Enum.Font.GothamMedium,
        TextXAlignment = Enum.TextXAlignment.Left, TextTruncate = Enum.TextTruncate.AtEnd }, parent)
end
local function button(parent, text, pos, size, color)
    local b = make("TextButton", { Text = text, Position = pos, Size = size, BackgroundColor3 = color or C.card,
        BorderSizePixel = 0, TextColor3 = C.text, TextSize = 13, Font = Enum.Font.GothamBold,
        TextTruncate = Enum.TextTruncate.AtEnd }, parent)
    round(b)
    return b
end

local main = make("Frame", { Size = UDim2.new(1, 0, 1, 0), BackgroundTransparency = 1, BorderSizePixel = 0 }, host)
label(main, "Tick items and ARM. They are bought the moment they are listed again.", UDim2.fromOffset(12, 6),
    UDim2.fromOffset(W - 160, 24), C.sub, 12)

local function list(x, width)
    local sf = make("ScrollingFrame", { Position = UDim2.fromOffset(x, 36), Size = UDim2.fromOffset(width, H - 108),
        BackgroundTransparency = 1, BorderSizePixel = 0, ScrollBarThickness = 3, CanvasSize = UDim2.new(),
        AutomaticCanvasSize = Enum.AutomaticSize.Y }, main)
    make("UIListLayout", { Padding = UDim.new(0, 4), SortOrder = Enum.SortOrder.LayoutOrder }, sf)
    return sf
end
local peopleList = list(8, 160)
local itemList = list(176, W - 184)

local allBtn = button(main, "Tick all", UDim2.fromOffset(8, H - 66), UDim2.fromOffset(78, 30))
local noneBtn = button(main, "Clear", UDim2.fromOffset(90, H - 66), UDim2.fromOffset(78, 30))
local armBtn = button(main, "ARM", UDim2.fromOffset(176, H - 66), UDim2.fromOffset(W - 290, 30), C.accent)
local anyBox = make("TextBox", { Position = UDim2.fromOffset(W - 108, H - 66), Size = UDim2.fromOffset(100, 30),
    BackgroundColor3 = C.card, BorderSizePixel = 0, TextColor3 = C.text, TextSize = 12, Font = Enum.Font.GothamMedium,
    Text = "", PlaceholderText = "any item <=", ClearTextOnFocus = false }, main)
round(anyBox)
local statusLbl = label(main, status, UDim2.fromOffset(12, H - 30), UDim2.fromOffset(W - 24, 22), C.sub, 12)

local selected -- userId as a string
local editing = false
local peopleSig, itemSig = "", ""

local function sortedKeys(t)
    local keys = {}
    for k in pairs(t) do keys[#keys + 1] = k end
    table.sort(keys)
    return keys
end

local function clear(container)
    for _, c in ipairs(container:GetChildren()) do
        if c:IsA("GuiObject") then c:Destroy() end
    end
end

local drawItems

local function drawPeople(data)
    local rows, inServer = {}, {}
    local me = Players.LocalPlayer
    for _, p in ipairs(Players:GetPlayers()) do
        if p ~= me then
            local key = tostring(p.UserId)
            inServer[key] = true
            local listings = data and listingsOf(data, p.UserId) or {}
            if remember(p.UserId, p.Name, listings) and key == selected then dirty = true end
            local u = S.users[key]
            rows[#rows + 1] = { key = key, name = p.Name, n = #listings, armed = u and u.armed, here = true }
        end
    end
    for key, u in pairs(S.users) do
        if not inServer[key] then rows[#rows + 1] = { key = key, name = u.name, n = 0, armed = u.armed, here = false } end
    end
    table.sort(rows, function(a, b)
        if (a.armed == true) ~= (b.armed == true) then return a.armed == true end
        if (a.n > 0) ~= (b.n > 0) then return a.n > 0 end
        if a.here ~= b.here then return a.here end
        return a.name:lower() < b.name:lower()
    end)
    local sig = tostring(selected)
    for _, r in ipairs(rows) do sig ..= ";" .. r.key .. "," .. r.n .. tostring(r.armed) .. tostring(r.here) end
    if sig == peopleSig then return end
    peopleSig = sig
    clear(peopleList)
    for i, r in ipairs(rows) do
        local tail = r.armed and "  [armed]" or r.n > 0 and ("  (" .. r.n .. ")") or (not r.here and "  (away)") or ""
        local b = button(peopleList, r.name .. tail, UDim2.new(), UDim2.new(1, -6, 0, 28),
            r.key == selected and C.accent or C.card)
        b.LayoutOrder = i
        b.MouseButton1Click:Connect(function()
            selected, editing, dirty = r.key, false, true
            if not S.users[r.key] then say(r.name .. " has no booth items seen yet") end
        end)
    end
end

local function numberBox(row, x, value, onSet)
    local box = make("TextBox", { Position = UDim2.fromOffset(x, 5), Size = UDim2.fromOffset(58, 24),
        BackgroundColor3 = C.bg, BorderSizePixel = 0, TextColor3 = C.text, TextSize = 12, Font = Enum.Font.GothamMedium,
        Text = value and tostring(value) or "", ClearTextOnFocus = false }, row)
    round(box)
    box.Focused:Connect(function() editing = true end)
    box.FocusLost:Connect(function()
        editing = false
        local n = tonumber((box.Text:gsub("[,%s]", "")))
        if n and n >= 1 and n < 1e12 then onSet(math.floor(n)); save() end
        dirty = true
    end)
end

drawItems = function()
    local u = selected and S.users[selected]
    armBtn.Text = not u and "ARM" or u.armed and ("ARMED for " .. u.name .. " - tap to stop") or ("ARM for " .. u.name)
    armBtn.BackgroundColor3 = u and u.armed and C.good or C.accent
    local sig = tostring(selected)
    if sig ~= itemSig:match("^[^;]*") then anyBox.Text = u and u.anyMax and tostring(u.anyMax) or "" end
    if u then
        for _, key in ipairs(sortedKeys(u.items)) do
            local it = u.items[key]
            sig ..= ";" .. key .. "," .. it.price .. "," .. it.count .. "," .. tostring(it.on) .. "," .. tostring(it.max) .. "," .. tostring(it.qty)
        end
    end
    if sig == itemSig then return end
    itemSig = sig
    clear(itemList)
    if not u then
        label(itemList, "No items yet. Pick a player with a booth.", UDim2.new(), UDim2.new(1, 0, 0, 24), C.sub)
        return
    end
    local head = make("Frame", { Size = UDim2.new(1, -6, 0, 18), BackgroundTransparency = 1, LayoutOrder = 0 }, itemList)
    label(head, "item / lowest price seen", UDim2.fromOffset(40, 0), UDim2.fromOffset(170, 18), C.sub, 11)
    label(head, "max price", UDim2.fromOffset(218, 0), UDim2.fromOffset(60, 18), C.sub, 11)
    label(head, "how many", UDim2.fromOffset(282, 0), UDim2.fromOffset(60, 18), C.sub, 11)
    local keys = sortedKeys(u.items)
    table.sort(keys, function(a, b)
        local x, y = u.items[a], u.items[b]
        if x.price ~= y.price then return x.price > y.price end
        return a < b
    end)
    for i, key in ipairs(keys) do
        local it = u.items[key]
        local row = make("Frame", { Size = UDim2.new(1, -6, 0, 34), BackgroundColor3 = C.card, BorderSizePixel = 0, LayoutOrder = i }, itemList)
        round(row)
        local tick = button(row, it.on and "X" or "", UDim2.fromOffset(6, 5), UDim2.fromOffset(24, 24), it.on and C.good or C.bg)
        tick.MouseButton1Click:Connect(function()
            setTicked(it, not it.on)
            resetTries(); save(); dirty = true
        end)
        label(row, displayName(it.type, it.name), UDim2.fromOffset(40, 2), UDim2.fromOffset(170, 16))
        label(row, ("%s  x%d  %s"):format(tostring(it.price), it.count, it.type), UDim2.fromOffset(40, 18), UDim2.fromOffset(170, 14), C.sub, 11)
        if it.on then
            numberBox(row, 218, it.max, function(n) it.max = n; resetTries() end)
            numberBox(row, 282, it.qty, function(n) it.qty = n end)
        end
    end
end

anyBox.FocusLost:Connect(function()
    local u = selected and S.users[selected]
    if not u then return end
    local n = tonumber((anyBox.Text:gsub("[,%s]", "")))
    u.anyMax = n and n >= 1 and n < 1e12 and math.floor(n) or nil
    resetTries(); save(); dirty = true
    say(u.anyMax and ("Will buy anything from %s up to %d when armed"):format(u.name, u.anyMax) or "Any-item rule off")
end)

local function tickAll(on)
    local u = selected and S.users[selected]
    if not u then return end
    for _, it in pairs(u.items) do setTicked(it, on) end
    if not on then u.armed = false end
    resetTries(); save(); dirty = true
end
allBtn.MouseButton1Click:Connect(function() tickAll(true) end)
noneBtn.MouseButton1Click:Connect(function() tickAll(false) end)
armBtn.MouseButton1Click:Connect(function()
    local u = selected and S.users[selected]
    if not u then say("Pick a player first"); return end
    if not u.armed then
        local any = u.anyMax ~= nil
        for _, it in pairs(u.items) do any = any or it.on end
        if not any then say("Tick at least one item"); return end
    end
    u.armed = not u.armed
    resetTries(); save(); dirty = true
    say(u.armed and ("Armed: waiting on " .. u.name) or ("Stopped watching " .. u.name))
end)

local function drawTick()
    drawPeople(boothData())
    if not editing and dirty then
        dirty = false
        drawItems()
    end
    statusLbl.Text = status
end

-- Buy loop: every frame. GUI loop: twice a second.
task.spawn(function()
    while current() do
        local ok, err = pcall(buyTick)
        if not ok then say("Error: " .. tostring(err)); task.wait(1) end
        task.wait()
    end
end)
task.spawn(function()
    while current() do
        local ok, err = pcall(drawTick)
        if not ok then say("GUI error: " .. tostring(err)) end
        task.wait(0.5)
    end
end)

return function()
    for key, u in pairs(S.users) do
        if u.armed and Players:GetPlayerByUserId(tonumber(key)) then return true end
    end
    return false
end
end

local boothHolding -- set by the Booth page

local function buildGui()
Themes.load(S.theme)
-- GUI ---------------------------------------------------------------------------
-- Theme: "cat cafe". Cocoa glass, peach accent, cream secondary, side rail.

local C = {
    bg = T(27, 19, 24),
    surface = T(39, 27, 33),
    card = T(53, 37, 44),
    cardHi = T(72, 50, 58),
    line = T(112, 80, 88),
    accent = T(255, 163, 128),
    accent2 = T(255, 214, 165),
    accentDim = T(104, 54, 58),
    text = T(255, 243, 232),
    sub = T(199, 169, 166),
    mute = T(146, 116, 118),
    good = T(168, 226, 170),
    bad = T(255, 96, 110),
    warn = T(255, 208, 120),
    onAccent = T(45, 22, 24),
}
table.insert(Themes.tables, C)

local EASE = Enum.EasingStyle.Quint

local function make(class, props, parentInst)
    local inst = Instance.new(class)
    for k, v in pairs(props) do inst[k] = v end
    if parentInst then inst.Parent = parentInst end
    return inst
end

local function round(inst, r) return make("UICorner", { CornerRadius = UDim.new(0, r) }, inst) end

local function stroke(inst, color, th, transparency)
    return make("UIStroke", {
        Color = color, Thickness = th or 1, Transparency = transparency or 0,
        ApplyStrokeMode = Enum.ApplyStrokeMode.Border,
    }, inst)
end

local function pad(inst, l, t, r, b)
    return make("UIPadding", {
        PaddingLeft = UDim.new(0, l), PaddingTop = UDim.new(0, t or l),
        PaddingRight = UDim.new(0, r or l), PaddingBottom = UDim.new(0, b or t or l),
    }, inst)
end

local function tween(inst, props, t, style, dir)
    if not t or t <= 0 then
        for k, v in pairs(props) do inst[k] = v end
        return
    end
    TweenService:Create(inst, TweenInfo.new(t, style or EASE, dir or Enum.EasingDirection.Out), props):Play()
end

local function label(parentInst, text, size, color, font, xAlign)
    return make("TextLabel", {
        BackgroundTransparency = 1, Text = text, TextSize = size, TextColor3 = color,
        Font = font or Enum.Font.Gotham, TextXAlignment = xAlign or Enum.TextXAlignment.Left,
        TextTruncate = Enum.TextTruncate.AtEnd,
    }, parentInst)
end

local btnColors = setmetatable({}, { __mode = "k" })
local function setBtnColor(btn, base, textColor)
    local rec = btnColors[btn]
    if rec then
        rec.base, rec.hover = base, base:Lerp(Color3.new(1, 1, 1), 0.1)
    end
    tween(btn, { BackgroundColor3 = base }, 0.18)
    if textColor then tween(btn, { TextColor3 = textColor }, 0.18) end
end

local function button(text, parentInst, size, base, textColor)
    base = base or C.card
    local b = make("TextButton", {
        Text = text, Font = Enum.Font.GothamMedium, TextSize = 13, TextColor3 = textColor or C.text,
        BackgroundColor3 = base, BorderSizePixel = 0, AutoButtonColor = false, Size = size,
    }, parentInst)
    round(b, 9)
    local st = stroke(b, C.line, 1, 0.65)
    local sc = make("UIScale", {}, b)
    btnColors[b] = { base = base, hover = base:Lerp(Color3.new(1, 1, 1), 0.1) }
    b.MouseEnter:Connect(function()
        tween(b, { BackgroundColor3 = btnColors[b].hover }, 0.14)
        tween(st, { Color = C.accent, Transparency = 0.4 }, 0.14)
    end)
    b.MouseLeave:Connect(function()
        tween(b, { BackgroundColor3 = btnColors[b].base }, 0.18)
        tween(st, { Color = C.line, Transparency = 0.65 }, 0.18)
        tween(sc, { Scale = 1 }, 0.14)
    end)
    b.MouseButton1Down:Connect(function() tween(sc, { Scale = 0.96 }, 0.08) end)
    b.MouseButton1Up:Connect(function() tween(sc, { Scale = 1 }, 0.16, Enum.EasingStyle.Back) end)
    return b
end

local function inputBox(parentInst, placeholder, pos, size)
    local box = make("TextBox", {
        Position = pos, Size = size, BackgroundColor3 = C.surface, BorderSizePixel = 0,
        Text = "", PlaceholderText = placeholder, PlaceholderColor3 = C.mute, TextColor3 = C.text,
        Font = Enum.Font.GothamMedium, TextSize = 13, ClearTextOnFocus = false,
        TextXAlignment = Enum.TextXAlignment.Left,
    }, parentInst)
    round(box, 9)
    local st = stroke(box, C.line, 1, 0.35)
    pad(box, 10, 0, 10, 0)
    box.Focused:Connect(function()
        tween(st, { Color = C.accent, Transparency = 0 }, 0.16)
        tween(box, { BackgroundColor3 = C.card }, 0.16)
    end)
    box.FocusLost:Connect(function()
        tween(st, { Color = C.line, Transparency = 0.35 }, 0.2)
        tween(box, { BackgroundColor3 = C.surface }, 0.2)
    end)
    return box
end

local function scroller(parentInst, pos, size)
    local sf = make("ScrollingFrame", {
        Position = pos, Size = size, BackgroundColor3 = C.surface, BackgroundTransparency = 0.25, BorderSizePixel = 0,
        ScrollBarThickness = 2, ScrollBarImageColor3 = C.accent, ScrollBarImageTransparency = 0.25,
        CanvasSize = UDim2.new(), AutomaticCanvasSize = Enum.AutomaticSize.Y,
        ScrollingDirection = Enum.ScrollingDirection.Y,
        ElasticBehavior = Enum.ElasticBehavior.WhenScrollable,
    }, parentInst)
    round(sf, 12)
    stroke(sf, C.line, 1, 0.55)
    make("UIListLayout", { Padding = UDim.new(0, 5), SortOrder = Enum.SortOrder.LayoutOrder }, sf)
    pad(sf, 6)
    return sf
end

local function clearGuiChildren(container)
    for _, c in ipairs(container:GetChildren()) do
        if c:IsA("GuiObject") then c:Destroy() end
    end
end

local function guiParent()
    if gethui then
        local ok, h = pcall(gethui)
        if ok and h then return h end
    end
    local ok, cg = pcall(function() return game:GetService("CoreGui") end)
    if ok and cg then return cg end
    return Players.LocalPlayer:WaitForChild("PlayerGui")
end

local guiRoot = guiParent()
local old = guiRoot:FindFirstChild("WrenchAutoBuy")
if old then old:Destroy() end

local screen = make("ScreenGui", {
    Name = "WrenchAutoBuy", ResetOnSpawn = false, ZIndexBehavior = Enum.ZIndexBehavior.Sibling, DisplayOrder = 50,
}, guiRoot)

-- Window frame --------------------------------------------------------------------------
-- shell (position / size / scale, never clips) > main (CanvasGroup: fades as one piece) + rim (glow border)

local HEADER_H, FOOT_H, RAIL_W = 48, 108, 108
local viewport = (workspace.CurrentCamera and workspace.CurrentCamera.ViewportSize) or Vector2.new(1280, 720)
local WIN_W = 600 + RAIL_W -- phones scale the whole window down (fit)
local WIN_H = math.clamp(math.floor(viewport.Y - 20), 420, 580)

local winX = S.winPos and S.winPos.x or 0
-- Phones have a short viewport: scale the whole window down so the footer/Start button stay on screen.
local fit = math.min(1, (viewport.X - 16) / WIN_W, (viewport.Y - 16) / WIN_H)
local winY = S.winPos and S.winPos.y or -math.floor(WIN_H * fit / 2)

local shell = make("Frame", {
    AnchorPoint = Vector2.new(0.5, 0), Size = UDim2.fromOffset(WIN_W, WIN_H),
    Position = UDim2.new(0.5, winX, 0.5, winY + 16), BackgroundTransparency = 1, BorderSizePixel = 0,
}, screen)
local shellScale = make("UIScale", { Scale = 0.96 * fit }, shell)

local main = make("CanvasGroup", {
    Size = UDim2.new(1, 0, 1, 0), BackgroundTransparency = 1, BorderSizePixel = 0,
    GroupTransparency = 1,
}, shell)
round(main, 16)
-- A UIGradient directly on a CanvasGroup multiplies EVERYTHING inside it (that made all text near-black),
-- so the gradient lives on a plain background frame that sits behind the content instead.
local bgFill = make("Frame", {
    Size = UDim2.new(1, 0, 1, 0), BackgroundColor3 = Color3.new(1, 1, 1), BorderSizePixel = 0,
}, main)
make("UIGradient", {
    Color = ColorSequence.new(T(48, 32, 40), T(22, 15, 20)), Rotation = 90,
}, bgFill)

local rim = make("Frame", { Size = UDim2.new(1, 0, 1, 0), BackgroundTransparency = 1, BorderSizePixel = 0, ZIndex = 100 }, shell)
round(rim, 16)
local rimStroke = stroke(rim, Color3.new(1, 1, 1), 1.4, 1)
make("UIGradient", {
    Color = ColorSequence.new({
        ColorSequenceKeypoint.new(0, T(232, 160, 140)),
        ColorSequenceKeypoint.new(0.55, T(84, 54, 66)),
        ColorSequenceKeypoint.new(1, T(255, 190, 120)),
    }),
    Rotation = 90,
}, rimStroke)

-- soft top-edge highlight (the light line along the top of the card)
local topGlow = make("Frame", {
    Position = UDim2.new(0, 0, 0, 0), Size = UDim2.new(1, 0, 0, 1), BackgroundColor3 = C.accent2, BorderSizePixel = 0, ZIndex = 5,
}, main)
make("UIGradient", {
    Transparency = NumberSequence.new({
        NumberSequenceKeypoint.new(0, 1), NumberSequenceKeypoint.new(0.5, 0.3), NumberSequenceKeypoint.new(1, 1),
    }),
}, topGlow)

local windowShown = true
local function showWindow(v, instant)
    windowShown = v
    if v then
        screen.Enabled = true
        tween(main, { GroupTransparency = 0 }, instant and 0 or 0.28)
        tween(shellScale, { Scale = fit }, instant and 0 or 0.32)
        tween(rimStroke, { Transparency = 0.25 }, instant and 0 or 0.28)
    else
        tween(main, { GroupTransparency = 1 }, 0.18)
        tween(shellScale, { Scale = 0.97 * fit }, 0.18)
        tween(rimStroke, { Transparency = 1 }, 0.18)
        task.delay(0.2, function()
            if not windowShown and screen.Parent then screen.Enabled = false end
        end)
    end
end

-- intro
tween(shell, { Position = UDim2.new(0.5, winX, 0.5, winY) }, 0.35)
showWindow(true)

-- Header
local header = make("Frame", { Size = UDim2.new(1, 0, 0, HEADER_H), BackgroundColor3 = C.surface, BackgroundTransparency = 0.45, BorderSizePixel = 0 }, main)
do -- cat face logo
    local function part(x, y, w, h, radius, color, turn, z)
        local f = make("Frame", { Position = UDim2.fromOffset(x, y), Size = UDim2.fromOffset(w, h), Rotation = turn or 0,
            BackgroundColor3 = color, BorderSizePixel = 0, ZIndex = z or 2 }, header)
        if radius > 0 then round(f, radius) end
    end
    part(10, 12, 10, 10, 2, C.accent, 45, 1) -- ears
    part(22, 12, 10, 10, 2, C.accent, 45, 1)
    part(9, 16, 24, 20, 9, C.accent)          -- head
    part(14, 23, 4, 5, 2, C.onAccent, 0, 3)   -- eyes
    part(24, 23, 4, 5, 2, C.onAccent, 0, 3)
    part(19, 29, 4, 3, 1, C.accent2, 0, 3)    -- nose
end
Themes.dress(header, make, round, C.accent2, TweenService)
local titleLbl = label(header, "autobuy", 16, C.text, Enum.Font.GothamBold)
titleLbl.Position, titleLbl.Size = UDim2.new(0, 36, 0, 7), UDim2.new(0, 120, 0, 20)
titleLbl.TextStrokeColor3, titleLbl.TextStrokeTransparency = Color3.new(1, 1, 1), 0.92
local subLbl = label(header, "cat cafe  =^.^=", 11, C.sub)
subLbl.Position, subLbl.Size = UDim2.new(0, 36, 0, 27), UDim2.new(0, 120, 0, 14)

local pill = make("Frame", {
    AnchorPoint = Vector2.new(1, 0.5), Position = UDim2.new(1, -86, 0.5, 0), Size = UDim2.fromOffset(92, 24),
    BackgroundColor3 = C.card, BorderSizePixel = 0,
}, header)
round(pill, 8)
local pillStroke = stroke(pill, C.sub, 1, 0.7)
local pillLabel = label(pill, "IDLE", 11, C.sub, Enum.Font.GothamBold, Enum.TextXAlignment.Center)
pillLabel.Size = UDim2.new(1, 0, 1, 0)

local function titleButton(text, xOffset, color)
    local b = button(text, header, UDim2.fromOffset(28, 28), C.card, color)
    b.Position = UDim2.new(1, xOffset, 0, 10)
    b.Font = Enum.Font.GothamBold
    b.TextSize = 14
    return b
end
local minBtn = titleButton("-", -72, C.text)
local closeBtn = titleButton("X", -38, C.bad)
make("Frame", { Position = UDim2.new(0, 0, 1, -1), Size = UDim2.new(1, 0, 0, 1), BackgroundColor3 = C.line, BackgroundTransparency = 0.45, BorderSizePixel = 0 }, header)

-- Side rail
local tabBar = make("Frame", { Position = UDim2.new(0, 0, 0, HEADER_H), Size = UDim2.new(0, RAIL_W, 1, -HEADER_H), BackgroundColor3 = C.surface, BackgroundTransparency = 0.35, BorderSizePixel = 0 }, main)
make("Frame", { Position = UDim2.new(1, -1, 0, 0), Size = UDim2.new(0, 1, 1, 0), BackgroundColor3 = C.line, BackgroundTransparency = 0.5, BorderSizePixel = 0 }, tabBar)
local tabButtons, pages = {}, {}
-- the leaf-green pill that slides to the open page
local indicator = make("Frame", { Position = UDim2.fromOffset(8, 24), Size = UDim2.fromOffset(RAIL_W - 16, 28), BackgroundColor3 = C.accentDim, BorderSizePixel = 0 }, tabBar)
round(indicator, 14)
stroke(indicator, C.accent, 1, 0.45)
do
    local bud = make("Frame", { Position = UDim2.fromOffset(8, 11), Size = UDim2.fromOffset(6, 6), BackgroundColor3 = C.accent, BorderSizePixel = 0 }, indicator)
    round(bud, 3)
end

local pageBase = UDim2.new(0, RAIL_W, 0, HEADER_H)
local tabY = {}
do
    local y = 6
    for _, group in ipairs(NAV) do
        local head = label(tabBar, string.upper(group.name), 10, C.mute, Enum.Font.GothamBold)
        head.Position, head.Size = UDim2.fromOffset(16, y), UDim2.fromOffset(RAIL_W - 24, 16)
        y += 18
        for _, name in ipairs(group.pages) do
            local tb = make("TextButton", {
                Position = UDim2.fromOffset(8, y), Size = UDim2.fromOffset(RAIL_W - 16, 28), ZIndex = 2,
                BackgroundTransparency = 1, Text = NAV.labels[name] or name, Font = Enum.Font.GothamBold, TextSize = 12,
                TextColor3 = C.sub, AutoButtonColor = false,
            }, tabBar)
            tabButtons[name], tabY[name] = tb, y
            y += 30
        end
        y += 4
    end
end
for _, name in ipairs(TABS) do
    pages[name] = make("CanvasGroup", {
        Position = pageBase, Size = UDim2.new(1, -RAIL_W, 1, -(HEADER_H + FOOT_H)),
        BackgroundTransparency = 1, Visible = false, GroupTransparency = 0,
    }, main)
end

-- Footer
local footer = make("Frame", { Position = UDim2.new(0, RAIL_W, 1, -FOOT_H), Size = UDim2.new(1, -RAIL_W, 0, FOOT_H), BackgroundColor3 = C.surface, BackgroundTransparency = 0.4, BorderSizePixel = 0 }, main)
make("Frame", { Size = UDim2.new(1, 0, 0, 1), BackgroundColor3 = C.line, BackgroundTransparency = 0.45, BorderSizePixel = 0 }, footer)
local banner = make("Frame", { Position = UDim2.new(0, 10, 0, 8), Size = UDim2.new(1, -20, 0, 26), BackgroundColor3 = C.card, BorderSizePixel = 0 }, footer)
round(banner, 9)
local bannerStroke = stroke(banner, C.sub, 1, 0.8)
local bannerLabel = label(banner, "Not running", 13, C.sub, Enum.Font.GothamBold, Enum.TextXAlignment.Center)
bannerLabel.Size = UDim2.new(1, -12, 1, 0)
bannerLabel.Position = UDim2.new(0, 6, 0, 0)

-- Queue progress: glowing bar with tick marks and a badge (bought/total, percent)
local progTrack = make("Frame", {
    Position = UDim2.new(0, 10, 0, 44), Size = UDim2.new(1, -122, 0, 10), BackgroundColor3 = C.bg, BackgroundTransparency = 0.2, BorderSizePixel = 0,
}, footer)
round(progTrack, 5)
stroke(progTrack, C.accent2, 1, 0.7)
local progFill = make("Frame", { Size = UDim2.new(0, 0, 1, 0), BackgroundColor3 = C.accent, BorderSizePixel = 0, Visible = false }, progTrack)
round(progFill, 5)
local progFillStroke = stroke(progFill, C.accent, 2, 0.62)
make("UIGradient", { Color = ColorSequence.new(C.accent, T(255, 205, 150)) }, progFill)
for i = 1, 5 do
    make("Frame", {
        Position = UDim2.new(i / 6, 0, 0.5, -2), Size = UDim2.fromOffset(1, 4), BackgroundColor3 = C.accent2,
        BackgroundTransparency = 0.45, BorderSizePixel = 0, ZIndex = 3,
    }, progTrack)
end
local pctBadge = make("Frame", {
    Position = UDim2.new(1, -102, 0, 39), Size = UDim2.fromOffset(92, 20), BackgroundColor3 = T(78, 44, 46), BorderSizePixel = 0,
}, footer)
round(pctBadge, 7)
local pctStroke = stroke(pctBadge, C.accent, 1, 0.6)
local pctLabel = label(pctBadge, "0/0 · 0%", 11, C.accent, Enum.Font.GothamBold, Enum.TextXAlignment.Center)
pctLabel.Size = UDim2.new(1, 0, 1, 0)

-- Start / Stop button: dark glass with an ember glow, a light orbiting the rim, hover shine.
-- Gradients live on child frames, never on the button itself, so the label keeps its colour.
local WHITE = Color3.new(1, 1, 1)
local startBtn = make("TextButton", {
    Position = UDim2.new(0, 10, 0, 60), Size = UDim2.fromOffset(150, 40),
    BackgroundTransparency = 1, Text = "", AutoButtonColor = false, BorderSizePixel = 0,
}, footer)
round(startBtn, 12)
local startScale = make("UIScale", {}, startBtn)

local startGlow = make("Frame", { Size = UDim2.new(1, 0, 1, 0), BackgroundTransparency = 1, BorderSizePixel = 0 }, startBtn)
round(startGlow, 12)
local startGlowStroke = stroke(startGlow, C.accent, 6, 0.85)

local function startFill(c1, c2, transparency)
    local f = make("Frame", {
        Size = UDim2.new(1, 0, 1, 0), BackgroundColor3 = WHITE, BackgroundTransparency = transparency,
        BorderSizePixel = 0, ClipsDescendants = true,
    }, startBtn)
    round(f, 12)
    make("UIGradient", { Color = ColorSequence.new(c1, c2), Rotation = 90 }, f)
    return f
end
-- idle: near-black glass that heats up to a crimson ember at the bottom edge
local goFill = startFill(T(62, 34, 40), T(214, 106, 92), 0)
-- running: calm dark glass
local stopFill = startFill(T(42, 29, 36), T(24, 17, 22), 1)

local shine = make("Frame", {
    AnchorPoint = Vector2.new(0.5, 0.5), Position = UDim2.new(0, -30, 0.5, 0), Size = UDim2.new(0, 22, 1.8, 0),
    Rotation = 20, BackgroundColor3 = WHITE, BackgroundTransparency = 0.88, BorderSizePixel = 0,
}, goFill)

-- thin light line along the top edge (same trick as the window's top highlight)
local topLine = make("Frame", {
    Position = UDim2.new(0, 14, 0, 1), Size = UDim2.new(1, -28, 0, 1), BackgroundColor3 = WHITE,
    BorderSizePixel = 0, ZIndex = 3,
}, startBtn)
make("UIGradient", {
    Transparency = NumberSequence.new({
        NumberSequenceKeypoint.new(0, 1), NumberSequenceKeypoint.new(0.5, 0.35), NumberSequenceKeypoint.new(1, 1),
    }),
}, topLine)

-- rim: a bright spot that orbits the border forever
local startRim = stroke(startBtn, WHITE, 1.6, 0.05)
local rimGrad = make("UIGradient", {
    Color = ColorSequence.new({
        ColorSequenceKeypoint.new(0, T(255, 163, 128)),
        ColorSequenceKeypoint.new(0.3, T(140, 72, 70)),
        ColorSequenceKeypoint.new(0.5, T(255, 236, 208)),
        ColorSequenceKeypoint.new(0.7, T(140, 72, 70)),
        ColorSequenceKeypoint.new(1, T(255, 163, 128)),
    }),
}, startRim)
TweenService:Create(rimGrad, TweenInfo.new(3.2, Enum.EasingStyle.Linear, Enum.EasingDirection.Out, -1),
    { Rotation = 360 }):Play()

local startLbl = label(startBtn, "START", 15, WHITE, Enum.Font.GothamBold, Enum.TextXAlignment.Center)
startLbl.Size, startLbl.ZIndex = UDim2.new(1, 0, 1, 0), 4
startLbl.TextStrokeColor3, startLbl.TextStrokeTransparency = C.accent, 0.82

local startRunning = false
local function renderStart(running)
    startRunning = running
    startLbl.Text = running and "STOP" or "START"
    tween(goFill, { BackgroundTransparency = running and 1 or 0 }, 0.25)
    tween(stopFill, { BackgroundTransparency = running and 0 or 1 }, 0.25)
    tween(startLbl, { TextColor3 = running and C.accent or WHITE }, 0.25)
    tween(startRim, { Transparency = running and 0.5 or 0.05 }, 0.25)
end

startBtn.MouseEnter:Connect(function()
    tween(startScale, { Scale = 1.025 }, 0.16)
    if not startRunning then
        shine.Position = UDim2.new(0, -30, 0.5, 0)
        tween(shine, { Position = UDim2.new(1, 30, 0.5, 0) }, 0.6, Enum.EasingStyle.Quad)
    end
end)
startBtn.MouseLeave:Connect(function() tween(startScale, { Scale = 1 }, 0.16) end)
startBtn.MouseButton1Down:Connect(function() tween(startScale, { Scale = 0.96 }, 0.08) end)
startBtn.MouseButton1Up:Connect(function() tween(startScale, { Scale = 1.025 }, 0.18, Enum.EasingStyle.Back) end)

task.spawn(function() -- slow breathing glow while idle, nearly off while running
    local up = false
    while current() do
        up = not up
        tween(startGlowStroke, { Transparency = startRunning and 0.94 or (up and 0.6 or 0.88) }, 1.3,
            Enum.EasingStyle.Sine, Enum.EasingDirection.InOut)
        task.wait(1.3)
    end
end)

local infoLabel = label(footer, "", 12, C.text, Enum.Font.GothamMedium)
infoLabel.Position, infoLabel.Size = UDim2.new(0, 172, 0, 60), UDim2.new(1, -182, 0, 20)
statusLabel = label(footer, "Ready. Add items to the queue, then press Start.", 12, C.sub)
statusLabel.Position, statusLabel.Size = UDim2.new(0, 172, 0, 82), UDim2.new(1, -182, 0, 18)

local function updateProgress()
    local total, bought = 0, 0
    for _, e in ipairs(S.items) do
        total += e.count
        bought += e.count - e.remaining
    end
    local frac = total > 0 and math.clamp(bought / total, 0, 1) or 0
    local pct = math.floor(frac * 100 + 0.5)
    local done = total > 0 and bought >= total
    local col = done and C.good or C.accent
    pctLabel.Text = ("%d/%d · %d%%"):format(bought, total, pct)
    pctLabel.TextColor3 = col
    tween(pctStroke, { Color = col }, 0.2)
    tween(pctBadge, { BackgroundColor3 = done and T(52, 68, 44) or T(78, 44, 46) }, 0.2)
    progFill.Visible = frac > 0
    tween(progFill, { Size = UDim2.new(frac, 0, 1, 0), BackgroundColor3 = col }, 0.35)
    tween(progFillStroke, { Color = col }, 0.35)
end

-- Dragging / minimizing / closing
do
    local dragging, dragStart, startP = false, nil, nil
    header.InputBegan:Connect(function(input)
        if input.UserInputType == Enum.UserInputType.MouseButton1 or input.UserInputType == Enum.UserInputType.Touch then
            dragging, dragStart, startP = true, input.Position, shell.Position
            input.Changed:Connect(function()
                if input.UserInputState == Enum.UserInputState.End then
                    dragging = false
                    S.winPos = { x = shell.Position.X.Offset, y = shell.Position.Y.Offset }
                    saveSettings()
                end
            end)
        end
    end)
    conns[#conns + 1] = UserInputService.InputChanged:Connect(function(input)
        if dragging and (input.UserInputType == Enum.UserInputType.MouseMovement or input.UserInputType == Enum.UserInputType.Touch) then
            local d = input.Position - dragStart
            shell.Position = UDim2.new(startP.X.Scale, startP.X.Offset + d.X, startP.Y.Scale, startP.Y.Offset + d.Y)
        end
    end)
end

local minimized = false
minBtn.MouseButton1Click:Connect(function()
    minimized = not minimized
    tabBar.Visible, footer.Visible = not minimized, not minimized
    for _, pg in pairs(pages) do pg.Visible = false end
    if not minimized then pages[S.tab].Visible = true end
    tween(shell, { Size = UDim2.fromOffset(WIN_W, minimized and HEADER_H or WIN_H) }, 0.28)
    minBtn.Text = minimized and "+" or "-"
end)

conns[#conns + 1] = UserInputService.InputBegan:Connect(function(input, processed)
    if not processed and input.KeyCode == Config.ToggleKey then showWindow(not windowShown) end
end)

-- Toast ------------------------------------------------------------------------------------

local toastFrame, toastId = nil, 0
toastFn = function(text, kind)
    toastId += 1
    local myId = toastId
    if toastFrame then toastFrame:Destroy() end
    local col = (kind == "good" and C.good) or (kind == "bad" and C.bad) or (kind == "warn" and C.warn) or C.accent
    local shown = UDim2.new(0.5, 0, 0, HEADER_H + 8)
    local hidden = UDim2.new(0.5, 0, 0, HEADER_H - 40)
    local f = make("Frame", {
        AnchorPoint = Vector2.new(0.5, 0), Position = hidden, Size = UDim2.new(1, -40, 0, 34),
        BackgroundColor3 = C.cardHi, BorderSizePixel = 0, ZIndex = 50,
    }, main)
    round(f, 10)
    stroke(f, col, 1.2, 0.35)
    local bar = make("Frame", { Size = UDim2.new(0, 4, 1, -12), Position = UDim2.new(0, 8, 0, 6), BackgroundColor3 = col, BorderSizePixel = 0, ZIndex = 51 }, f)
    round(bar, 2)
    local t = label(f, text, 13, C.text, Enum.Font.GothamMedium)
    t.Position, t.Size, t.ZIndex = UDim2.new(0, 22, 0, 0), UDim2.new(1, -30, 1, 0), 51
    toastFrame = f
    tween(f, { Position = shown }, 0.32, Enum.EasingStyle.Back)
    task.delay(3.5, function()
        if toastId == myId and f.Parent then
            tween(f, { Position = hidden }, 0.22)
            task.delay(0.25, function() if f.Parent then f:Destroy() end end)
        end
    end)
end

-- Shared UI state -------------------------------------------------------------------------

local lastListings, lastTokens = {}, nil
local skipIds = {}
local failCounts = {}   -- listing id -> failed buy attempts
local readySince, waitStart = nil, nil
local serverEnteredAt = os.clock()
local notifiedNone = false
local foundNotified = {}
local refreshList, refreshQueue, updateSelected, updateButtons, showTab

local bannerKinds = {
    idle = { C.card, C.sub },
    none = { T(78, 30, 40), C.bad },
    found = { T(46, 70, 48), C.good },
    warn = { T(58, 46, 24), C.warn },
}
for _, k in pairs(bannerKinds) do table.insert(Themes.tables, k) end
local function setBanner(text, kind)
    local k = bannerKinds[kind] or bannerKinds.idle
    tween(banner, { BackgroundColor3 = k[1] }, 0.22)
    tween(bannerLabel, { TextColor3 = k[2] }, 0.22)
    tween(bannerStroke, { Color = k[2], Transparency = kind and kind ~= "idle" and 0.55 or 0.8 }, 0.22)
    bannerLabel.Text = text
end

-- Browse page --------------------------------------------------------------------------------

local pBrowse = pages.Browse
local searchBox = inputBox(pBrowse, "search items...", UDim2.new(0, 10, 0, 10), UDim2.new(1, -356, 0, 32))
local refreshBtn = button("Refresh", pBrowse, UDim2.fromOffset(64, 32), C.card, C.text)
refreshBtn.Position = UDim2.new(1, -272, 0, 10)

local listedBtn = button("All", pBrowse, UDim2.fromOffset(56, 32), C.card, C.text)
listedBtn.Position = UDim2.new(1, -336, 0, 10)
local function renderListedBtn()
    listedBtn.Text = S.listedOnly and "Listed" or "All"
    setBtnColor(listedBtn, S.listedOnly and C.accentDim or C.card, C.text)
end

local seg = make("Frame", { Position = UDim2.new(1, -200, 0, 10), Size = UDim2.fromOffset(190, 32), BackgroundColor3 = C.surface, BorderSizePixel = 0 }, pBrowse)
round(seg, 10)
stroke(seg, C.line, 1, 0.5)
pad(seg, 3)
local typeButtons = {}
for i, t in ipairs({ "Sword", "Emote", "Explosion" }) do
    local b = button(t, seg, UDim2.new(1 / 3, 0, 1, 0), C.surface, C.sub)
    b.TextSize = 12
    b.Position = UDim2.new((i - 1) / 3, 0, 0, 0)
    typeButtons[t] = b
end

local listFrame = scroller(pBrowse, UDim2.new(0, 10, 0, 50), UDim2.new(1, -20, 1, -168))
-- Virtualized list: the catalog has thousands of rows, so only the rows in view exist.
do
    local layout = listFrame:FindFirstChildOfClass("UIListLayout")
    if layout then layout:Destroy() end
    listFrame.AutomaticCanvasSize = Enum.AutomaticSize.None
end

local detail = make("Frame", { Position = UDim2.new(0, 10, 1, -110), Size = UDim2.new(1, -20, 0, 100), BackgroundColor3 = C.surface, BackgroundTransparency = 0.25, BorderSizePixel = 0 }, pBrowse)
round(detail, 12)
stroke(detail, C.line, 1, 0.5)
local selectedLabel = label(detail, "", 14, C.text, Enum.Font.GothamBold)
selectedLabel.Position, selectedLabel.Size = UDim2.new(0, 12, 0, 8), UDim2.new(1, -140, 0, 20)
local selectedSub = label(detail, "", 12, C.sub)
selectedSub.Position, selectedSub.Size = UDim2.new(0, 12, 0, 29), UDim2.new(1, -24, 0, 16)

local fieldsRow = make("Frame", { Position = UDim2.new(0, 12, 0, 56), Size = UDim2.new(1, -24, 0, 32), BackgroundTransparency = 1 }, detail)
make("UIListLayout", { FillDirection = Enum.FillDirection.Horizontal, Padding = UDim.new(0, 8), SortOrder = Enum.SortOrder.LayoutOrder }, fieldsRow)
local priceBox = inputBox(fieldsRow, "max price", UDim2.new(), UDim2.new(0.22, -7, 1, 0))
local rapBox = inputBox(fieldsRow, "% under RAP", UDim2.new(), UDim2.new(0.2, -7, 1, 0))
local countBox = inputBox(fieldsRow, "qty", UDim2.new(), UDim2.new(0.12, -7, 1, 0))
local cheapBtn = button("Cheapest", fieldsRow, UDim2.new(0.2, -7, 1, 0), C.card, C.text)
local addBtn = button("Add to queue", fieldsRow, UDim2.new(0.26, -7, 1, 0), C.accent, C.onAccent)
addBtn.Font = Enum.Font.GothamBold

local curPrice, curRap, curCount = nil, nil, 1
local function readFields()
    local p = tonumber(priceBox.Text)
    if p and p == p and p > 0 and p < math.huge then curPrice = p else curPrice = nil end
    local r = tonumber((rapBox.Text:gsub("%%", "")))
    if r and r == r and r > 0 and r < 100 then curRap = r else curRap = nil end
    curCount = math.clamp(math.floor(tonumber(countBox.Text) or 1), 1, 999)
    S.priceText, S.rapText, S.countText = priceBox.Text, rapBox.Text, countBox.Text
end

-- Queue page ---------------------------------------------------------------------------------

local pQueue = pages.Queue
local queueSummary = label(pQueue, "", 13, C.sub, Enum.Font.GothamMedium)
queueSummary.Position, queueSummary.Size = UDim2.new(0, 14, 0, 10), UDim2.new(1, -240, 0, 30)
local resetBtn = button("Reset progress", pQueue, UDim2.fromOffset(112, 30), C.card, C.text)
resetBtn.Position = UDim2.new(1, -222, 0, 10)
local clearBtn = button("Clear all", pQueue, UDim2.fromOffset(100, 30), C.card, C.bad)
clearBtn.Position = UDim2.new(1, -110, 0, 10)
local queueList = scroller(pQueue, UDim2.new(0, 10, 0, 50), UDim2.new(1, -20, 1, -60))

-- Server page --------------------------------------------------------------------------------

local pServer = pages.Server
local serverList = make("ScrollingFrame", {
    Position = UDim2.new(0, 10, 0, 10), Size = UDim2.new(1, -20, 1, -20), BackgroundTransparency = 1, BorderSizePixel = 0,
    ScrollBarThickness = 2, ScrollBarImageColor3 = C.accent, ScrollBarImageTransparency = 0.25, CanvasSize = UDim2.new(),
    AutomaticCanvasSize = Enum.AutomaticSize.Y, ScrollingDirection = Enum.ScrollingDirection.Y,
}, pServer)
make("UIListLayout", { Padding = UDim.new(0, 8), SortOrder = Enum.SortOrder.LayoutOrder }, serverList)
pad(serverList, 0, 0, 6, 0)

local function rowCard(order, height)
    local row = make("Frame", { Size = UDim2.new(1, 0, 0, height), LayoutOrder = order, BackgroundColor3 = C.card, BackgroundTransparency = 0.15, BorderSizePixel = 0 }, serverList)
    round(row, 12)
    stroke(row, C.line, 1, 0.6)
    return row
end

local function titleSub(row, title, sub, rightGap)
    local t = label(row, title, 14, C.text, Enum.Font.GothamBold)
    t.Position, t.Size = UDim2.new(0, 14, 0, 9), UDim2.new(1, -rightGap, 0, 18)
    local s = label(row, sub, 11, C.sub)
    s.Position, s.Size = UDim2.new(0, 14, 0, 29), UDim2.new(1, -rightGap, 0, 16)
end

local function toggleRow(order, title, sub, get, set)
    local row = rowCard(order, 54)
    titleSub(row, title, sub, 90)
    local track = make("TextButton", {
        AnchorPoint = Vector2.new(1, 0.5), Position = UDim2.new(1, -14, 0.5, 0), Size = UDim2.fromOffset(44, 24),
        BackgroundColor3 = C.line, Text = "", AutoButtonColor = false, BorderSizePixel = 0,
    }, row)
    round(track, 12)
    local trackStroke = stroke(track, C.accent, 2, 1)
    local knob = make("Frame", { Size = UDim2.fromOffset(18, 18), Position = UDim2.new(0, 3, 0.5, -9), BackgroundColor3 = C.text, BorderSizePixel = 0 }, track)
    round(knob, 9)
    local function render(animate)
        local on = get()
        local d = animate and 0.22 or 0
        tween(track, { BackgroundColor3 = on and C.accent or C.line }, d)
        tween(trackStroke, { Transparency = on and 0.7 or 1 }, d)
        tween(knob, { Position = on and UDim2.new(1, -21, 0.5, -9) or UDim2.new(0, 3, 0.5, -9) }, d, Enum.EasingStyle.Back)
    end
    track.MouseButton1Click:Connect(function()
        set(not get())
        render(true)
    end)
    render(false)
    Sync[#Sync + 1] = function() render(false) end
    return render
end

local function numberRow(order, title, sub, get, set, minV, maxV)
    local row = rowCard(order, 54)
    titleSub(row, title, sub, 110)
    local box = inputBox(row, "", UDim2.new(1, -94, 0.5, -16), UDim2.fromOffset(80, 32))
    box.TextXAlignment = Enum.TextXAlignment.Center
    box.Text = tostring(get())
    Sync[#Sync + 1] = function() box.Text = tostring(get()) end
    box.FocusLost:Connect(function()
        local n = tonumber(box.Text)
        if n and n == n then set(math.clamp(math.floor(n), minV, maxV)) end
        box.Text = tostring(get())
    end)
end

local function afterToggle() saveSettings(); updateButtons() end

toggleRow(1, "Auto-hop", "Leave the server when nothing was bought",
    function() return S.autoHop end,
    function(v) S.autoHop = v; afterToggle() end)

toggleRow(2, "Auto-run", "Start by itself when you join the game",
    function() return S.autoRun end,
    function(v)
        if v then
            local ok, info = installAutoRun()
            if ok then
                S.autoRun, S.autoRunPath = true, info
                notify("Auto-run installed", "good")
            else
                notify(info, "bad")
            end
        else
            removeAutoRun()
            S.autoRun = false
            notify("Auto-run removed", "warn")
        end
        afterToggle()
    end)

numberRow(3, "Hop highest size", "Random hops never pick a server with more players than this",
    function() return S.hopStart end,
    function(n) S.hopStart = n; saveSettings() end, 1, 100)

numberRow(4, "Hop lowest size", "Random hops stay at or above this many players",
    function() return S.hopFloor end,
    function(n) S.hopFloor = n; saveSettings() end, 1, 100)

numberRow(5, "Stay before hopping", "Seconds in a server with nothing to buy",
    function() return S.staySeconds end,
    function(n) S.staySeconds = n; saveSettings() end, 1, 600)

toggleRow(6, "Turbo hop", "Leave as soon as the booths settle with nothing to buy",
    function() return S.turbo end,
    function(v) S.turbo = v; saveSettings() end)

local infoCard = rowCard(6, 104)
local serverInfo = make("TextLabel", {
    Position = UDim2.new(0, 14, 0, 8), Size = UDim2.new(1, -28, 1, -16), BackgroundTransparency = 1, Text = "",
    Font = Enum.Font.Code, TextSize = 12, TextColor3 = C.sub, TextWrapped = true,
    TextXAlignment = Enum.TextXAlignment.Left, TextYAlignment = Enum.TextYAlignment.Top,
}, infoCard)

local actionRow = make("Frame", { Size = UDim2.new(1, 0, 0, 36), LayoutOrder = 7, BackgroundTransparency = 1 }, serverList)
make("UIListLayout", { FillDirection = Enum.FillDirection.Horizontal, Padding = UDim.new(0, 8) }, actionRow)
local hopNowBtn = button("Hop now", actionRow, UDim2.new(0.5, -4, 1, 0), C.accentDim, C.text)
local clearVisitedBtn = button("Clear visited memory", actionRow, UDim2.new(0.5, -4, 1, 0), C.card, C.text)

-- Log page -----------------------------------------------------------------------------------

local pLog = pages.Log
local copyLogBtn = button("Copy log", pLog, UDim2.fromOffset(100, 30), C.card, C.text)
copyLogBtn.Position = UDim2.new(1, -220, 0, 10)
local clearLogBtn = button("Clear view", pLog, UDim2.fromOffset(100, 30), C.card, C.text)
clearLogBtn.Position = UDim2.new(1, -110, 0, 10)
local logTitle = label(pLog, "Activity", 13, C.sub, Enum.Font.GothamMedium)
logTitle.Position, logTitle.Size = UDim2.new(0, 14, 0, 10), UDim2.new(0, 120, 0, 30)
local logList = scroller(pLog, UDim2.new(0, 10, 0, 50), UDim2.new(1, -20, 1, -60))
local logRows = {}

local function addLogLine(entry)
    local low = entry.text:lower()
    local col = C.sub
    if low:find("fail", 1, true) or low:find("error", 1, true) or low:find("gave up", 1, true) or low:find("timed out", 1, true) then
        col = C.bad
    elseif low:find("bought", 1, true) then
        col = C.good
    elseif low:find("hopping", 1, true) or low:find("warning", 1, true) then
        col = C.warn
    end
    local l = make("TextLabel", {
        Size = UDim2.new(1, 0, 0, 0), AutomaticSize = Enum.AutomaticSize.Y, BackgroundTransparency = 1,
        TextWrapped = true, Text = entry.time .. "  " .. entry.text, Font = Enum.Font.Code, TextSize = 12,
        TextColor3 = col, TextXAlignment = Enum.TextXAlignment.Left, TextYAlignment = Enum.TextYAlignment.Top,
        LayoutOrder = entry.n, TextTransparency = 1,
    }, logList)
    tween(l, { TextTransparency = 0 }, 0.25)
    logRows[#logRows + 1] = l
    if #logRows > Config.MaxLogLines then
        logRows[1]:Destroy()
        table.remove(logRows, 1)
    end
    task.defer(function()
        if logList.Parent then
            logList.CanvasPosition = Vector2.new(0, math.max(0, logList.AbsoluteCanvasSize.Y - logList.AbsoluteSize.Y))
        end
    end)
end
for _, entry in ipairs(logLines) do addLogLine(entry) end
onLogLine = addLogLine

do -- Booth page
    local host = make("Frame", { Size = UDim2.new(1, 0, 1, 0), BackgroundTransparency = 1, BorderSizePixel = 0 }, pages.Booth)
    task.spawn(function() -- waits on game data, so never blocks the window
        local ok, result = pcall(runBoothSniper, host, WIN_W - RAIL_W, WIN_H - HEADER_H - FOOT_H)
        if ok then boothHolding = result else log("booth sniper failed to start:", tostring(result)) end
    end)
end

do -- Themes page
    local page = pages.Themes
    local title = label(page, "Pick a theme. It changes right away and is saved.", 12, C.sub)
    title.Position, title.Size = UDim2.new(0, 14, 0, 6), UDim2.new(1, -28, 0, 20)
    local holder = make("ScrollingFrame", { Position = UDim2.new(0, 8, 0, 30), Size = UDim2.new(1, -16, 1, -34), BackgroundTransparency = 1,
        BorderSizePixel = 0, ScrollBarThickness = 3, CanvasSize = UDim2.fromOffset(0, 5 * 56) }, page)
    local picks = {}
    local function mark()
        for i, p in ipairs(picks) do
            p.name.Text = Themes.list[i][1] .. (Themes.current == i and "  (on)" or "")
            p.edge.Transparency = Themes.current == i and 0 or 0.85
        end
    end
    for i, theme in ipairs(Themes.list) do
        -- each card previews its own theme, so it is painted with fixed colours, not T()
        local pal = Themes.palette(i)
        local function col(k) local c = pal[k] return Color3.fromRGB(c[1], c[2], c[3]) end
        local card = make("TextButton", { Position = UDim2.new((i - 1) % 2 * 0.5, 4, 0, math.floor((i - 1) / 2) * 56 + 2),
            Size = UDim2.new(0.5, -10, 0, 50), BackgroundColor3 = Color3.new(1, 1, 1), BorderSizePixel = 0, Text = "", AutoButtonColor = false, Name = "ThemeCard" }, holder)
        round(card, 12)
        make("UIGradient", { Color = ColorSequence.new(col("22,15,20"), col("104,54,58")), Rotation = 20 }, card)
        local name = label(card, theme[1], 13, Color3.new(1, 1, 1), Enum.Font.GothamBold)
        name.Position, name.Size = UDim2.new(0, 12, 0, 6), UDim2.new(1, -24, 0, 18)
        name.TextStrokeColor3, name.TextStrokeTransparency = Color3.new(0, 0, 0), 0.6
        for n, k in ipairs({ "255,163,128", "255,214,165", "255,243,232", "112,80,88" }) do
            local dot = make("Frame", { Position = UDim2.fromOffset(12 + (n - 1) * 22, 30), Size = UDim2.fromOffset(16, 10), BackgroundColor3 = col(k), BorderSizePixel = 0 }, card)
            round(dot, 5)
        end
        local edge = stroke(card, Color3.new(1, 1, 1), 2, 0.85)
        picks[i] = { name = name, edge = edge, card = card }
        card.MouseButton1Click:Connect(function()
            if Themes.current == i then return end
            -- the preview cards keep their own colours
            holder.Parent = nil
            S.theme = theme[1]
            Themes.apply(theme[1], screen, btnColors)
            holder.Parent = page
            Themes.dress(header, make, round, C.accent2, TweenService)
            saveSettings()
            updateButtons()
            refreshQueue()
            refreshList()
            mark()
        end)
    end
    mark()
end

-- Alerts page ---------------------------------------------------------------------------------

local renderAlerts = buildAlertsPage({
    C = C, make = make, round = round, label = label, button = button, scroller = scroller, inputBox = inputBox,
    page = pages.Alerts, tab = tabButtons.Alerts, clear = clearGuiChildren,
    changed = function()
        refreshQueue()
        updateButtons()
    end,
})

-- Smalls page ---------------------------------------------------------------------------------

buildSmallsPage({
    C = C, make = make, label = label, button = button, inputBox = inputBox, page = pages.Smalls,
    done = function(typ)
        S.filterType = typ
        updateButtons()
        refreshList()
        updateSelected()
        refreshQueue()
    end,
})

-- Config page ---------------------------------------------------------------------------------

buildConfigPage({
    C = C, make = make, round = round, stroke = stroke, pad = pad,
    label = label, button = button, inputBox = inputBox, notify = notify, page = pages.Config, discordPage = pages.Discord,
    afterImport = function()
        for _, fn in ipairs(Sync) do pcall(fn) end
        saveSettings()
        refreshQueue()
        updateButtons()
        refreshList()
    end,
})

-- Refreshers ---------------------------------------------------------------------------------

local function findSummary(name, typ)
    for _, e in ipairs(summarize(lastListings, typ, "")) do
        if e.name == name then return e end
    end
    return nil
end

updateSelected = function()
    addBtn.Text = Bulk.n > 0 and ("Add all (%d)"):format(Bulk.n) or "Add to queue"
    cheapBtn.Text = Bulk.n > 0 and "Clear" or "Cheapest"
    if Bulk.n > 0 then
        selectedLabel.Text = ("%d item(s) ticked"):format(Bulk.n)
        selectedLabel.TextColor3 = C.accent
        selectedSub.Text = Bulk.breakdown() .. "  |  price and qty apply to every ticked item"
    elseif S.selItem then
        selectedLabel.Text = displayName(S.selType, S.selItem)
        selectedLabel.TextColor3 = C.accent
        local e = findSummary(S.selItem, S.selType)
        if e then
            selectedSub.Text = ("%s (%s)  |  %d listing(s) here, from %s Tokens"):format(tostring(S.selType), S.selItem, e.count, tostring(e.min))
        else
            selectedSub.Text = ("%s (%s)  |  not listed in this server right now"):format(tostring(S.selType), S.selItem)
        end
    else
        selectedLabel.Text = "Nothing selected"
        selectedLabel.TextColor3 = C.sub
        selectedSub.Text = "Click an item above to set a max price and quantity."
    end
end

updateButtons = function()
    renderListedBtn()
    for name, b in pairs(typeButtons) do
        if S.filterType == name then setBtnColor(b, C.accent, C.onAccent) else setBtnColor(b, C.surface, C.sub) end
    end
    renderStart(S.running)
    updateSelected()
end

local function selectItem(name, typ, entry)
    S.selItem, S.selType = name, typ
    S.filterType = typ
    if entry then
        priceBox.Text = entry.maxPrice and tostring(entry.maxPrice) or ""
        rapBox.Text = entry.rapPct and tostring(entry.rapPct) or ""
        countBox.Text = tostring(entry.count)
    end
    readFields()
    saveSettings()
    updateButtons()
    refreshList()
end

local ROW_H, ROW_STEP = 34, 39
local listItems, listTop, listLastFirst = {}, 0, -1

local function renderRows(force)
    local first = math.max(0, math.floor((listFrame.CanvasPosition.Y - listTop) / ROW_STEP))
    if not force and first == listLastFirst then return end
    listLastFirst = first
    clearGuiChildren(listFrame)
    if listTop > 0 then
        local note = label(listFrame, "Full catalog unavailable here: only items listed in this server show.", 12, C.warn)
        note.Position, note.Size = UDim2.new(0, 0, 0, 0), UDim2.new(1, 0, 0, 22)
    end
    if #listItems == 0 then
        local t = label(listFrame, #lastListings == 0 and S.listedOnly and "No listings loaded. Join a plaza server, then press Refresh." or "No items match.", 13, C.sub)
        t.Position, t.Size = UDim2.new(0, 0, 0, listTop), UDim2.new(1, 0, 0, 28)
        t.TextXAlignment = Enum.TextXAlignment.Center
        return
    end
    local visibleCount = math.ceil(math.max(listFrame.AbsoluteSize.Y, 200) / ROW_STEP) + 2
    for i = first + 1, math.min(#listItems, first + visibleCount) do
        local e = listItems[i]
        local selected = (S.selItem == e.name and S.selType == e.type)
        local base = selected and C.cardHi or C.card
        local row = make("TextButton", {
            Position = UDim2.new(0, 0, 0, listTop + (i - 1) * ROW_STEP), Size = UDim2.new(1, 0, 0, ROW_H),
            BorderSizePixel = 0, Text = "", BackgroundColor3 = base, AutoButtonColor = false,
        }, listFrame)
        round(row, 9)
        if selected then stroke(row, C.accent, 1.2, 0.1) end
        local ticked = Bulk.has(e.type, e.name)
        local tick = make("TextButton", {
            Position = UDim2.new(0, 8, 0.5, -11), Size = UDim2.fromOffset(22, 22), BorderSizePixel = 0,
            Text = "", AutoButtonColor = false, BackgroundColor3 = C.surface,
        }, row)
        round(tick, 6)
        local tickStroke = stroke(tick, ticked and C.accent or C.line, 1.2, ticked and 0.1 or 0.3)
        local tickFill = make("Frame", {
            AnchorPoint = Vector2.new(0.5, 0.5), Position = UDim2.new(0.5, 0, 0.5, 0), Size = UDim2.fromOffset(12, 12),
            BackgroundColor3 = C.accent, BorderSizePixel = 0, Visible = ticked,
        }, tick)
        round(tickFill, 3)
        tick.MouseButton1Click:Connect(function()
            local on, capped = Bulk.toggle(e.type, e.name)
            if capped then notify(("Tick limit is %d items"):format(Config.MaxBulk), "warn") return end
            tickFill.Visible = on
            tween(tickStroke, { Color = on and C.accent or C.line, Transparency = on and 0.1 or 0.3 }, 0.12)
            updateSelected()
        end)
        local n = label(row, e.display, 13, C.text, Enum.Font.GothamMedium)
        n.Position, n.Size = UDim2.new(0, 40, 0, 0), UDim2.new(1, -290, 1, 0)
	local rap = Rap.get(e.type, e.name)
	local r = label(row, "RAP " .. (rap and tostring(rap) or "?"), 12, C.sub, Enum.Font.Gotham, Enum.TextXAlignment.Right)
	r.Position, r.Size = UDim2.new(1, -245, 0, 0), UDim2.fromOffset(90, ROW_H)
        local c = label(row, e.count > 0 and ("x" .. e.count) or "", 12, C.sub, Enum.Font.Gotham, Enum.TextXAlignment.Center)
        c.Position, c.Size = UDim2.new(1, -150, 0, 0), UDim2.fromOffset(40, ROW_H)
        local p = label(row, e.count > 0 and ("from " .. tostring(e.min)) or "not listed", 12, e.count > 0 and C.accent2 or C.mute, Enum.Font.GothamBold, Enum.TextXAlignment.Right)
        p.Position, p.Size = UDim2.new(1, -104, 0, 0), UDim2.fromOffset(94, ROW_H)
        row.MouseEnter:Connect(function() tween(row, { BackgroundColor3 = C.cardHi }, 0.12) end)
        row.MouseLeave:Connect(function() tween(row, { BackgroundColor3 = base }, 0.16) end)
        row.MouseButton1Click:Connect(function()
            local existing
            for _, q in ipairs(S.items) do
                if q.type == e.type and q.name == e.name then existing = q break end
            end
            selectItem(e.name, e.type, existing)
        end)
    end
end

refreshList = function()
    listItems = summarize(lastListings, S.filterType, searchBox.Text, (not S.listedOnly) and getCatalog() or nil, S.listedOnly)
    listTop = (not S.listedOnly and not catalogReady[S.filterType]) and 26 or 0
    listFrame.CanvasSize = UDim2.new(0, 0, 0, listTop + math.max(#listItems, 1) * ROW_STEP + 12)
    searchBox.PlaceholderText = ("search %d items..."):format(#listItems)
    renderRows(true)
    updateSelected()
end

listFrame:GetPropertyChangedSignal("CanvasPosition"):Connect(function() renderRows(false) end)

do -- "Tick shown": ticks every row the current filter shows; when all of them are already ticked it unticks them
    local tickAll = button("Tick shown", detail, UDim2.fromOffset(104, 22), C.card, C.text)
    tickAll.Position = UDim2.new(1, -116, 0, 6)
    tickAll.TextSize = 11
    tickAll.MouseButton1Click:Connect(function()
        local allOn = #listItems > 0
        for _, e in ipairs(listItems) do
            if not Bulk.has(e.type, e.name) then allOn = false break end
        end
        local capped = false
        for _, e in ipairs(listItems) do
            if allOn then
                if Bulk.has(e.type, e.name) then Bulk.toggle(e.type, e.name) end
            elseif not Bulk.has(e.type, e.name) then
                local _, hitCap = Bulk.toggle(e.type, e.name)
                if hitCap then capped = true break end
            end
        end
        if capped then notify(("Tick limit is %d items"):format(Config.MaxBulk), "warn") end
        renderRows(true)
        updateSelected()
    end)
end

local queuePage = 1
queueList.Size = UDim2.new(1, -20, 1, -100)
local prevBtn = button("< Prev", pQueue, UDim2.fromOffset(80, 28), C.card, C.text)
prevBtn.Position = UDim2.new(0, 10, 1, -40)
local nextBtn = button("Next >", pQueue, UDim2.fromOffset(80, 28), C.card, C.text)
nextBtn.Position = UDim2.new(1, -90, 1, -40)
local pageLabel = label(pQueue, "", 12, C.sub, Enum.Font.GothamMedium, Enum.TextXAlignment.Center)
pageLabel.Position, pageLabel.Size = UDim2.new(0, 100, 1, -40), UDim2.new(1, -200, 0, 28)
prevBtn.MouseButton1Click:Connect(function() queuePage -= 1 queueList.CanvasPosition = Vector2.new() refreshQueue() end)
nextBtn.MouseButton1Click:Connect(function() queuePage += 1 queueList.CanvasPosition = Vector2.new() refreshQueue() end)

refreshQueue = function()
    clearGuiChildren(queueList)
    local left = 0
    for _, e in ipairs(S.items) do
        if e.remaining > 0 then left += 1 end
    end
    local size = Config.QueuePageSize
    local pageCount = math.max(1, math.ceil(#S.items / size))
    queuePage = math.clamp(queuePage, 1, pageCount)
    pageLabel.Text = ("page %d of %d  |  %d / %d slots"):format(queuePage, pageCount, #S.items, Config.MaxQueueItems)
    for i = (queuePage - 1) * size + 1, math.min(#S.items, queuePage * size) do
        local e = S.items[i]
        local done = e.remaining <= 0
        local bought = e.count - e.remaining
        local card = make("TextButton", {
            Size = UDim2.new(1, 0, 0, 62), LayoutOrder = i, BackgroundColor3 = C.card, BorderSizePixel = 0,
            Text = "", AutoButtonColor = false,
        }, queueList)
        round(card, 10)
        card.MouseEnter:Connect(function() tween(card, { BackgroundColor3 = C.cardHi }, 0.12) end)
        card.MouseLeave:Connect(function() tween(card, { BackgroundColor3 = C.card }, 0.16) end)
        local n = label(card, displayName(e.type, e.name), 14, done and C.good or C.text, Enum.Font.GothamBold)
        n.Position, n.Size = UDim2.new(0, 12, 0, 7), UDim2.new(1, -120, 0, 18)
        local _, held = RapWatch.safe(e.type, e.name, 0)
        local s = label(card, ("%s  |  %s  |  %s%s"):format(e.type, limitText(e),
            done and "done" or ("%d of %d bought"):format(bought, e.count),
            S.overrides[e.type .. "|" .. e.name] and e.rapPct and "  |  MY VALUE " .. tostring(S.overrides[e.type .. "|" .. e.name])
                or (held and e.rapPct) and "  |  RAP PROTECTED" or ""), 11, held and e.rapPct and C.warn or C.sub)
        s.Position, s.Size = UDim2.new(0, 12, 0, 27), UDim2.new(1, -120, 0, 14)
        local track = make("Frame", { Position = UDim2.new(0, 12, 0, 47), Size = UDim2.new(1, -120, 0, 6), BackgroundColor3 = C.bg, BorderSizePixel = 0 }, card)
        round(track, 3)
        local fill = make("Frame", {
            Size = UDim2.new(math.clamp(bought / e.count, 0, 1), 0, 1, 0),
            BackgroundColor3 = done and C.good or C.accent, BorderSizePixel = 0,
        }, track)
        round(fill, 3)
        local mute = button("Mute", card, UDim2.fromOffset(52, 30), C.surface, C.sub)
        mute.Position = UDim2.new(1, -98, 0.5, -15)
        mute.MouseButton1Click:Connect(function()
            Alerts.mute(e.type, e.name)
            refreshQueue()
        end)
        local rm = button("X", card, UDim2.fromOffset(30, 30), C.surface, C.bad)
        rm.Position = UDim2.new(1, -40, 0.5, -15)
        rm.Font = Enum.Font.GothamBold
        rm.MouseButton1Click:Connect(function()
            for idx, item in ipairs(S.items) do
                if item == e then table.remove(S.items, idx) break end
            end
            saveSettings()
            refreshQueue()
        end)
        card.MouseButton1Click:Connect(function()
            selectItem(e.name, e.type, e)
            showTab("Browse")
        end)
    end
    if #S.items == 0 then
        local t = label(queueList, "Nothing queued yet. Pick an item in Browse, set a max price, press Add to queue.", 13, C.sub)
        t.Size, t.LayoutOrder, t.TextWrapped = UDim2.new(1, 0, 0, 56), 1, true
        t.TextTruncate = Enum.TextTruncate.None
        t.TextXAlignment = Enum.TextXAlignment.Center
    end
    queueSummary.Text = ("%d item(s)  |  %d still to buy"):format(#S.items, left)
    tabButtons.Queue.Text = #S.items > 0 and ("Queue (%d)"):format(#S.items) or "Queue"
    updateProgress()
end

local shownTab
showTab = function(name, instant)
    local changed = name ~= shownTab
    S.tab = name
    if not minimized then
        for t, pg in pairs(pages) do
            if t ~= name then pg.Visible = false end
        end
        local pg = pages[name]
        if changed and not instant then
            pg.GroupTransparency = 1
            pg.Position = pageBase + UDim2.fromOffset(0, 8)
            pg.Visible = true
            tween(pg, { GroupTransparency = 0, Position = pageBase }, 0.26)
        else
            pg.Visible = true
            pg.GroupTransparency = 0
            pg.Position = pageBase
        end
    end
    shownTab = name
    for t, b in pairs(tabButtons) do
        tween(b, { TextColor3 = (t == name) and C.text or C.sub }, instant and 0 or 0.2)
    end
    if tabY[name] then
        tween(indicator, { Position = UDim2.fromOffset(8, tabY[name]) }, instant and 0 or 0.32, Enum.EasingStyle.Back)
    end
    saveSettings()
end

for _, name in ipairs(TABS) do
    tabButtons[name].MouseButton1Click:Connect(function() showTab(name) end)
end

local function updateTokensLabel(tokens)
    lastTokens = tokens
end

local function chromeState()
    if hop.active then return "HOPPING", C.warn end
    if S.running then return "RUNNING", C.good end
    return "IDLE", C.sub
end

local function updateChrome()
    if Alerts.changed then renderAlerts() end
    local text, col = chromeState()
    pillLabel.Text = text
    tween(pillLabel, { TextColor3 = col }, 0.25)
    tween(pill, { BackgroundColor3 = col:Lerp(C.bg, 0.84) }, 0.25)
    tween(pillStroke, { Color = col }, 0.25)
    local hopIn = ""
    if S.running and S.autoHop and not hop.active then
        hopIn = ("  |  hop in %ds"):format(math.max(0, math.ceil(S.staySeconds - (os.clock() - serverEnteredAt))))
    end
    infoLabel.Text = ("Tokens %s  |  %d listings  |  %d/%d players%s"):format(
        lastTokens and tostring(lastTokens) or "?", #lastListings, #Players:GetPlayers(), Players.MaxPlayers, hopIn)
    local unlock = nextUnlockSeconds()
    serverInfo.Text = ("Visited (last %d min): %d\nCooling down:  %d\nLast server list: %d servers\nHops: random, %d max players, %d min\nNext unlock: %s"):format(
        math.floor(Config.VisitedTtlSeconds / 60), freshVisitedCount(), coolingCount(), hop.lastListSize,
        S.hopStart, math.min(S.hopFloor, S.hopStart), unlock and ("%d:%02d"):format(math.floor(unlock / 60), unlock % 60) or "-")
end

local lastTypesSummary = ""
local function scanOnce()
    Trace.mark("scan: waiting for booth data")
    local rep, err = getBoothRep()
    Bridge.scanError = not rep and (err or "Booths unavailable") or nil
    if not rep then
        setStatus(err or "Booths unavailable")
        return false
    end
    local data = rep.Data or rep._data
    if type(data) ~= "table" then
        setStatus("Booth data unreadable")
        return false
    end
    Trace.mark("scan: reading listings")
    lastListings = collectListings(data)
    local seenTypes, names = {}, {}
    for _, l in ipairs(lastListings) do
        if not seenTypes[l.type] then seenTypes[l.type] = true; names[#names + 1] = l.type end
    end
    table.sort(names)
    local summary = table.concat(names, ", ")
    if summary ~= lastTypesSummary then
        lastTypesSummary = summary
        log("listing types here:", summary)
    end
    return true
end

local function stopRun(reason)
    S.running = false
    saveSettings()
    updateButtons()
    refreshQueue()
    if reason then setStatus(reason) end
end

-- Buttons ------------------------------------------------------------------------------

for name, b in pairs(typeButtons) do
    b.MouseButton1Click:Connect(function()
        S.filterType = name
        listFrame.CanvasPosition = Vector2.new(0, 0)
        saveSettings()
        updateButtons()
        refreshList()
    end)
end

listedBtn.MouseButton1Click:Connect(function()
    S.listedOnly = not S.listedOnly
    listFrame.CanvasPosition = Vector2.new(0, 0)
    saveSettings()
    renderListedBtn()
    refreshList()
end)

searchBox:GetPropertyChangedSignal("Text"):Connect(function()
    listFrame.CanvasPosition = Vector2.new(0, 0)
    refreshList()
end)
priceBox.FocusLost:Connect(function() readFields(); saveSettings() end)
countBox.FocusLost:Connect(function() readFields(); saveSettings() end)
rapBox.FocusLost:Connect(function() readFields(); saveSettings() end)

refreshBtn.MouseButton1Click:Connect(function()
    boothTries = 0
    if scanOnce() then
        refreshList()
        updateTokensLabel(getTokens())
        notify("List refreshed", "good")
    else
        refreshList()
        notify("Could not read booths here", "bad")
    end
end)

cheapBtn.MouseButton1Click:Connect(function()
    if Bulk.n > 0 then -- in bulk mode this button is "Clear" (unticks everything)
        Bulk.clear()
        renderRows(true)
        updateSelected()
        return
    end
    if not S.selItem then notify("Pick an item first", "warn") return end
    local e = findSummary(S.selItem, S.selType)
    if not e then notify("That item is not listed in this server", "warn") return end
    priceBox.Text = tostring(e.min)
    readFields()
    saveSettings()
end)

addBtn.MouseButton1Click:Connect(function()
    readFields()
    if Bulk.n > 0 then -- bulk: one max price and one quantity for every ticked item
        if not (curPrice or curRap) then notify("Enter a max price or a % under RAP first", "warn") return end
        for _, t in ipairs(Bulk.list()) do S.muted[t.type .. "|" .. t.name] = nil end -- adding by hand unmutes
        Alerts.changed = true
        local added, updated, skipped = Bulk.apply(S.items, curPrice, curRap, curCount)
        Bulk.clear()
        saveSettings()
        refreshQueue()
        renderRows(true)
        updateSelected()
        local msg = ("Queued %d new, updated %d: %s each, buy %d each"):format(added, updated, limitText({ maxPrice = curPrice, rapPct = curRap }), curCount)
        if skipped > 0 then msg = msg .. (" (%d skipped: queue limit %d)"):format(skipped, Config.MaxQueueItems) end
        notify(msg, skipped > 0 and "warn" or "good")
        return
    end
    if not S.selItem then notify("Pick an item from the list first", "warn") return end
    if not (curPrice or curRap) then notify("Enter a max price or a % under RAP first", "warn") return end
    local entry = { type = S.selType, name = S.selItem, maxPrice = curPrice, rapPct = curRap, count = curCount, remaining = curCount }
    if not queueHas(S.items, entry.type, entry.name) and #S.items >= Config.MaxQueueItems then
        notify(("Queue is full (%d)"):format(Config.MaxQueueItems), "warn")
        return
    end
    if isHardMuted(entry.type, entry.name) then
        notify("That item is on the hardcoded mute list", "warn")
        return
    end
    S.muted[entry.type .. "|" .. entry.name] = nil -- adding by hand unmutes
    Alerts.changed = true
    local replaced = upsertItem(S.items, entry)
    saveSettings()
    refreshQueue()
    notify(("%s %s: %s, buy %d"):format(replaced and "Updated" or "Added", displayName(entry.type, entry.name), limitText(entry), curCount), "good")
end)

resetBtn.MouseButton1Click:Connect(function()
    for _, e in ipairs(S.items) do e.remaining = e.count end
    saveSettings()
    refreshQueue()
    notify("Progress reset", "warn")
end)

local clearArmed = false
clearBtn.MouseButton1Click:Connect(function()
    if not clearArmed then
        clearArmed = true
        clearBtn.Text = "Sure? click again"
        task.delay(3, function()
            clearArmed = false
            if clearBtn.Parent then clearBtn.Text = "Clear all" end
        end)
        return
    end
    clearArmed = false
    clearBtn.Text = "Clear all"
    S.items = {}
    saveSettings()
    refreshQueue()
end)

hopNowBtn.MouseButton1Click:Connect(function()
    if hop.active then notify("Already hopping", "warn") return end
    hopNow = true
    notify("Hop queued", "warn")
end)

clearVisitedBtn.MouseButton1Click:Connect(function()
    for id in pairs(visited) do visited[id] = nil end
    visited[game.JobId] = os.time()
    hop.cooldown = {}
    saveVisited(visited)
    notify("Visited memory cleared", "good")
end)

copyLogBtn.MouseButton1Click:Connect(function()
    local clip = setclipboard or toclipboard
    if not clip then notify("Executor has no setclipboard", "bad") return end
    local lines = {}
    for _, e in ipairs(logLines) do lines[#lines + 1] = e.time .. "  " .. e.text end
    pcall(clip, table.concat(lines, "\n"))
    notify("Log copied", "good")
end)

clearLogBtn.MouseButton1Click:Connect(function()
    for _, r in ipairs(logRows) do r:Destroy() end
    logRows = {}
end)

Bridge.toggle = function()
    if S.running then
        stopRun("Stopped")
        setBanner("Stopped", "idle")
        return
    end
    if #S.items == 0 and not S.snipe then
        notify("Add at least one item to the queue first", "warn")
        showTab("Queue")
        return
    end
    if not S.snipe then
        for _, e in ipairs(S.items) do
            if e.remaining <= 0 then e.remaining = e.count end
        end
    end
    S.running = true
    serverEnteredAt = os.clock()
    skipIds, notifiedNone, foundNotified, failCounts = {}, false, {}, {}
    saveSettings()
    updateButtons()
    refreshQueue()
    setBanner("Scanning this server...", "idle")
    setStatus("Running")
end
startBtn.MouseButton1Click:Connect(Bridge.toggle)

closeBtn.MouseButton1Click:Connect(function()
    S.running = false
    S.closed = true
    saveSettings()
    env.WrenchAutoBuyBoot = nil -- closing the window allows an immediate manual re-run
    alive = false
    hop.pending = nil
    for _, c in ipairs(conns) do c:Disconnect() end
    tween(main, { GroupTransparency = 1 }, 0.18)
    tween(shellScale, { Scale = 0.96 * fit }, 0.18)
    tween(rimStroke, { Transparency = 1 }, 0.18)
    task.delay(0.22, function() screen:Destroy() end)
end)

-- Scanner / buyer ------------------------------------------------------------------------

local stableCount, stableAt, rapPending = -1, 0, false
-- true when there is no reason to stay: the stay time ran out, or (turbo) the booths stopped changing
local function leaveReady()
    local now = os.clock()
    local elapsed = now - serverEnteredAt
    if elapsed >= S.staySeconds then return true end
    if not S.turbo then return false end
    local n = #lastListings
    if n ~= stableCount then stableCount, stableAt = n, now end
    if rapPending or n == 0 then return false end -- an empty list may just not have arrived yet
    if S.dealsOn and Bridge.enabled() and Bridge.counts and Bridge.counts.noRap > 0 and elapsed < Config.TurboMinSeconds * 2 then
        return false -- give RAP values a moment to load before judging the deals
    end
    return elapsed >= Config.TurboMinSeconds and now - stableAt >= Config.TurboStableSeconds
end

local function autoStep()
    if #S.items == 0 and not S.snipe then
        stopRun("Queue is empty, stopped")
        setBanner("Stopped", "idle")
        return "idle"
    end
    -- never buy (or judge "not found") before the game has finished loading
    local ready, missing = gameReady()
    if not ready then
        readySince = nil
        waitStart = waitStart or os.clock()
        serverEnteredAt = os.clock() -- the stay timer only starts once the game is loaded
        setBanner("Waiting for the game to load...", "warn")
        setStatus(("Waiting for the game to load (%s)"):format(missing))
        if (S.autoHop or S.snipe) and os.clock() - waitStart > Config.LoadTimeoutSeconds then
            log("game never finished loading, leaving this server")
            waitStart = nil
            return "hop"
        end
        return "idle"
    end
    waitStart = nil
    if not readySince then
        readySince = os.clock()
        serverEnteredAt = os.clock()
    end
    if os.clock() - readySince < (S.turbo and Config.TurboGraceSeconds or Config.ReadyGraceSeconds) then
        setBanner("Game loaded, starting...", "idle")
        return "idle"
    end
    if not scanOnce() then
        if S.snipe and os.clock() - serverEnteredAt >= S.staySeconds then return "hop" end
        setBanner("Not a plaza server", "none")
        return S.autoHop and "hop" or "idle"
    end
    rapPending = false
    if S.snipe then
        -- sniping never reaches the buying code below; Bridge.flush finishes the report before the hop
        setBanner("Sniping: posting deals, not buying", "idle")
        if leaveReady() then return "hop" end
        return "idle"
    end
    if S.tab == "Browse" then refreshList() end
    local tokens = getTokens()
    updateTokensLabel(tokens)

    local myId = Players.LocalPlayer.UserId
    local foundAny, tried = false, 0
    local idx = indexListings(lastListings)

    for i, e in ipairs(S.items) do
        if i % 200 == 0 then task.wait() end -- long queues must not stall a frame
        if e.remaining > 0 then
            local rap = e.rapPct and Rap.get(e.type, e.name, 3) or nil
            local override = S.overrides[e.type .. "|" .. e.name]
            if e.rapPct and override then rap = override elseif rap then rap = RapWatch.safe(e.type, e.name, rap) end
            if not e.rapPct then Rap.get(e.type, e.name) end -- no wait, only feeds the RAP watch
            if e.rapPct and not rap then
                rapPending = true
                setStatus(("RAP unknown for %s%s"):format(displayName(e.type, e.name),
                    e.maxPrice and ", using its max price only" or ", skipping it (no max price set)"))
            end
            local limit = entryLimit(e, rap)
            local present = {}
            if limit then
                for _, l in ipairs(findCandidates(idx[e.type .. "|" .. e.name] or {}, e, skipIds, myId, limit)) do
                    if Players:GetPlayerByUserId(l.ownerId) then present[#present + 1] = l end
                end
            end
            if #present > 0 then
                foundAny = true
                local msg = ('Found "%s" - buying now...'):format(displayName(e.type, e.name))
                setBanner(msg, "found")
                local key = e.type .. "|" .. e.name
                if not foundNotified[key] then
                    foundNotified[key] = true
                    notify(msg, "good")
                end
                for _, l in ipairs(present) do
                    if not S.running or e.remaining <= 0 or tried >= Config.MaxTriesPerScan then break end
                    local owner = Players:GetPlayerByUserId(l.ownerId)
                    local block = Rules.blocked(l.price, tokens)
                    if not owner or Rules.ignored(owner.Name) then
                        skipIds[l.id] = true
                    elseif block then
                        setBanner(('Found "%s" but the %s stops it'):format(displayName(e.type, e.name), block), "warn")
                    elseif tokens and l.price > tokens then
                        setBanner(('Found "%s" but you need %s Tokens (you have %s)'):format(displayName(e.type, e.name), tostring(l.price), tostring(tokens)), "warn")
                    else
                        tried += 1
                        local ok, a, b = pcall(buyViaGame, owner, l.id)
                        if ok and a then
                            skipIds[l.id] = true
                            e.remaining -= 1
                            S.spent = Rules.spentToday() + l.price
                            saveSettings()
                            refreshQueue()
                            notify(("Bought %s for %s"):format(displayName(e.type, e.name), tostring(l.price)), "good")
                            if Bridge.enabled() then
                                Bridge.push({ kind = "bought", target = e.type .. "|" .. e.name,
                                    item = displayName(e.type, e.name), type = e.type, price = l.price,
                                    rap = Rap.get(e.type, e.name), seller = owner and owner.Name or "?", job = game.JobId })
                                task.spawn(Bridge.sync)
                            end
                            Discord.send(("Bought %s for %s Tokens (%d still wanted)"):format(
                                displayName(e.type, e.name), tostring(l.price), e.remaining))
                            setStatus(("Bought %s for %s Tokens (%d left)"):format(displayName(e.type, e.name), tostring(l.price), e.remaining))
                            tokens = getTokens()
                            updateTokensLabel(tokens)
                        else
                            failCounts[l.id] = (failCounts[l.id] or 0) + 1
                            if failCounts[l.id] >= Config.MaxBuyRetries then skipIds[l.id] = true end
                            setStatus(("Buy failed (%d/%d): %s -> %s"):format(failCounts[l.id], Config.MaxBuyRetries,
                                displayName(e.type, e.name), tostring(ok and b or a)))
                        end
                        task.wait(1)
                    end
                end
            end
        end
    end

    local anyLeft = false
    for _, e in ipairs(S.items) do
        if e.remaining > 0 then anyLeft = true break end
    end
    if not anyLeft then
        notify("Everything bought. Staying in this server.", "good")
        Discord.send("Everything in the queue was bought.")
        stopRun("Done: everything in the queue was bought. Staying in this server.")
        setBanner("All items bought. Staying in this server.", "found")
        return "idle"
    end

    if not foundAny then
        setStatus(("Scanned %d listings, none match your queue"):format(#lastListings))
        setBanner("Chosen items not found in this server", "none")
        if not notifiedNone then
            notifiedNone = true
            notify("Chosen items not found in this server", "warn")
        end
    end

    if tried == 0 and S.autoHop and leaveReady() then
        return "hop"
    end
    return "idle"
end

-- Main ------------------------------------------------------------------------------------

priceBox.Text = S.priceText
countBox.Text = S.countText
rapBox.Text = S.rapText
readFields()
updateButtons()
refreshQueue()
task.spawn(refreshList) -- drawing the list must never block the loops below
showTab(S.tab, true)
updateChrome()

task.spawn(function()
    while current() do
        updateChrome()
        task.wait(0.5)
    end
end)

log(("build %s, job %s"):format(Trace.build, game.JobId))
task.spawn(function()
    local reported
    while current() do
        task.wait(2)
        if os.clock() - Trace.at > 15 and reported ~= Trace.at then
            reported = Trace.at
            log("STALLED at step:", Trace.stage)
        end
    end
end)

-- bot commands. Each returns the text posted back to Discord.
do
    local h = Bridge.handlers
    local lastIdleScan = 0
    local function findItems(wanted)
        local out, low = {}, wanted:lower()
        local typ, id = wanted:match("^(%a+)|(.+)$") -- exact item, sent by the Mute button
        if typ and Config.BuyTypes[typ] then return { { type = typ, name = id, display = id } } end
        for _, c in ipairs(getCatalog()) do
            if c.name:lower() == low or c.display:lower() == low then out[#out + 1] = c end
        end
        return out
    end
    h.status = function()
        return { snipe = S.snipe, error = Bridge.scanError, device = Players.LocalPlayer.Name, target = hop.pending, running = S.running, tokens = tostring(getTokens() or "?"), queue = #S.items,
            players = #Players:GetPlayers(), job = game.JobId, checked = Bridge.checked or 0 }
    end
    h.listings = function()
        if not S.running and os.clock() - lastIdleScan > 15 and gameReady() then
            lastIdleScan = os.clock()
            scanOnce()
        end
        return lastListings
    end
    h.start = function()
        if S.running then return "already running" end
        Bridge.toggle()
        return S.running and "started" or "not started: the queue is empty"
    end
    h.stop = function()
        if not S.running then return "already stopped" end
        Bridge.toggle()
        return "stopped"
    end
    h.hop = function()
        hopNow = true
        return "hopping"
    end
    h.queue = function()
        local lines = { ("%d item(s) queued"):format(#S.items) }
        for i = 1, math.min(#S.items, 25) do
            local e = S.items[i]
            lines[#lines + 1] = ("%s: %s, %d left"):format(displayName(e.type, e.name), limitText(e), e.remaining)
        end
        return table.concat(lines, "; ")
    end
    h.mute = function(arg)
        local found = findItems(arg)
        for _, c in ipairs(found) do Alerts.mute(c.type, c.name) end
        refreshQueue()
        return #found > 0 and ("muted " .. arg) or ("no item named " .. arg)
    end
    h.unmute = function(arg)
        local found = findItems(arg)
        for _, c in ipairs(found) do
            if isHardMuted(c.type, c.name) then return arg .. " is hardcoded muted" end
            S.muted[c.type .. "|" .. c.name] = nil
        end
        Alerts.changed = true
        saveSettings()
        return #found > 0 and ("unmuted " .. arg) or ("no item named " .. arg)
    end
    h.override = function(arg)
        local value, item = arg:match("^(%S+)%s+(.+)$")
        if not value then return "use: <value> <item name>, or off <item name>" end
        local amount = parseAmount(value)
        if value:lower() ~= "off" and not (amount and amount > 0 and amount < math.huge) then return "that value is not a number" end
        local found = findItems(item)
        if #found == 0 then return "no item named " .. item end
        for _, c in ipairs(found) do S.overrides[c.type .. "|" .. c.name] = amount end -- nil removes it
        Bridge.sent = {}
        saveSettings()
        refreshQueue()
        return amount and ("%s is now valued at %s"):format(item, tostring(amount)) or ("override removed for " .. item)
    end
    h.overrides = function()
        local lines = {}
        for key, v in pairs(S.overrides) do
            local typ, id = key:match("^(.-)|(.*)$")
            if typ then lines[#lines + 1] = ("%s: %s"):format(displayName(typ, id), tostring(v)) end
        end
        table.sort(lines)
        return #lines > 0 and table.concat(lines, "; ") or "no overrides"
    end
    h.bought = function(arg) -- another scanner bought one, so want one fewer here
        for _, e in ipairs(S.items) do
            if e.type .. "|" .. e.name == arg and e.remaining > 0 then
                e.remaining -= 1
                saveSettings()
                refreshQueue()
                break
            end
        end
        return nil
    end
    local function setSnipe(on)
        if on == S.snipe then return end
        -- switching modes always stops first, so sniping never turns into buying by itself
        if S.running then Bridge.toggle() end
        S.snipe = on
        saveSettings()
    end
    Bridge.setSnipe = setSnipe
    h.snipe = function(arg)
        arg = arg:lower()
        if arg ~= "on" and arg ~= "off" then return "use on or off (now " .. (S.snipe and "on" or "off") .. ")" end
        setSnipe(arg == "on")
        if S.snipe and not S.running then Bridge.toggle() end
        return S.snipe and "sniping: hopping and posting, not buying" or "snipe off and stopped. !start to auto-buy"
    end
    h.ranges = function(arg)
        if arg ~= "" then
            local rows = {}
            for part in arg:gmatch("[^,;]+") do
                local lo, hi, pct = part:match("^%s*([%d%.]+[kKmM]?)%s*%-%s*([%d%.]+[kKmM]?)%s*=%s*([%d%.]+)%%?%s*$")
                if not lo then return "use: 100-500=50, 500-1k=25" end
                rows[#rows + 1] = { min = lo, max = hi, pct = pct }
            end
            if #rows == 0 or #rows > 4 then return "give 1 to 4 ranges" end
            local _, problem = parseBands(rows)
            if problem then return problem end
            while #rows < 4 do rows[#rows + 1] = { min = "", max = "", pct = "" } end
            S.bands, Bridge.sent, Bridge.counts = rows, {}, nil
            saveSettings()
        end
        local out = {}
        for _, b in ipairs(S.bands) do
            if b.min ~= "" then out[#out + 1] = ("%s-%s=%s%%"):format(b.min, b.max, b.pct) end
        end
        return #out > 0 and table.concat(out, ", ") or "no ranges set"
    end
    h.stay = function(arg)
        local n = tonumber(arg)
        if not n or n < 3 or n > 600 then return "use 3 to 600 seconds" end
        S.staySeconds = math.floor(n)
        saveSettings()
        return ("staying %d s per server"):format(S.staySeconds)
    end
    h.turbo = function(arg)
        if arg == "on" or arg == "off" then
            S.turbo = arg == "on"
            saveSettings()
            for _, fn in ipairs(Sync) do pcall(fn) end
        end
        return "turbo is " .. (S.turbo and "on" or "off")
    end
    h.types = function(arg)
        if arg ~= "" then
            local chosen = {}
            for word in arg:lower():gmatch("%a+") do
                local typ = word:sub(1, 1):upper() .. word:sub(2):gsub("s$", "")
                if not Config.BuyTypes[typ] then return "types are sword, emote, explosion" end
                chosen[typ] = true
            end
            for typ in pairs(Config.BuyTypes) do
                if chosen[typ] then S.dealTypes[typ] = nil else S.dealTypes[typ] = false end
            end
            Bridge.sent = {}
            saveSettings()
        end
        local out = {}
        for typ in pairs(Config.BuyTypes) do
            if S.dealTypes[typ] ~= false then out[#out + 1] = typ end
        end
        table.sort(out)
        return "posting: " .. table.concat(out, ", ")
    end
    h.maxprice = function(arg)
        local n = arg == "0" and 0 or parseAmount(arg)
        if not n then return "use a price such as 5k, or 0 for no cap" end
        S.dealMaxPrice, Bridge.sent = n, {}
        saveSettings()
        return n == 0 and "no price cap" or ("only posting prices up to " .. tostring(n))
    end
    h.add = function(arg)
        local pct, item = arg:match("^([%d%.]+)%%?%s+(.+)$")
        pct = tonumber(pct)
        if not pct or pct <= 0 or pct >= 100 then return "use: <percent under> <item name>" end
        local added = 0
        for _, c in ipairs(findItems(item)) do
            if not isHardMuted(c.type, c.name) and (queueHas(S.items, c.type, c.name) or #S.items < Config.MaxQueueItems) then
                S.muted[c.type .. "|" .. c.name] = nil
                upsertItem(S.items, { type = c.type, name = c.name, rapPct = pct, count = 1, remaining = 1 })
                added += 1
            end
        end
        if added == 0 then return "nothing added: unknown name, hardcoded mute, or queue full" end
        Alerts.changed = true
        saveSettings()
        refreshQueue()
        return ("queued %s at %s%% under"):format(item, tostring(pct))
    end
    h.remove = function(arg)
        local removed = 0
        for _, c in ipairs(findItems(arg)) do
            for i = #S.items, 1, -1 do
                if S.items[i].type == c.type and S.items[i].name == c.name then
                    table.remove(S.items, i)
                    removed += 1
                end
            end
        end
        if removed > 0 then saveSettings() refreshQueue() end
        return removed > 0 and ("removed " .. arg) or (arg .. " is not in the queue")
    end
    h.rap = function(arg)
        local found = findItems(arg)
        if #found == 0 then return "no item named " .. arg end
        local out = {}
        for _, c in ipairs(found) do
            local cheapest
            for _, l in ipairs(lastListings) do
                if l.type == c.type and l.name == c.name and (not cheapest or l.price < cheapest) then cheapest = l.price end
            end
            out[#out + 1] = ("%s (%s): RAP %s, cheapest here %s"):format(displayName(c.type, c.name), c.type,
                tostring(Rap.get(c.type, c.name, 3) or "unknown"), tostring(cheapest or "not listed"))
        end
        return table.concat(out, "; ")
    end
    h.muted = function()
        local out = {}
        for key in pairs(S.muted) do
            local typ, id = key:match("^(.-)|(.*)$")
            if typ then out[#out + 1] = tostring(displayName(typ, id)) end
        end
        table.sort(out)
        return ("%d muted by you: %s | plus %d hardcoded"):format(#out, table.concat(out, ", "), #HardMuteNames)
    end
    h.stats = function()
        return ("servers hopped %d, deals sent %d, servers visited recently %d | this server: %s"):format(
            S.statHops, S.statDeals, freshVisitedCount(), Bridge.lastReport or "nothing checked yet (posts off, or no scan)")
    end
    h.settings = function()
        return ("snipe %s | ranges %s | %s | max price %s | stay %d s | min under %s%%"):format(
            S.snipe and "on" or "off", h.ranges(""), h.types(""), tostring(S.dealMaxPrice), S.staySeconds,
            tostring(S.dealMinPct))
    end
    h.deals = function(arg)
        local n = tonumber((arg:gsub("%%", "")))
        if arg:lower() == "on" then S.dealsOn = true
        elseif arg:lower() == "off" then S.dealsOn = false
        elseif n and n >= 0 and n < 100 then S.dealsOn, S.dealMinPct, Bridge.sent = true, n, {}
        else return "use on, off, or a number from 0 to 99" end
        saveSettings()
        return S.dealsOn and ("deals on, at least %s%% under RAP"):format(tostring(S.dealMinPct)) or "deals off"
    end
    h.join = function(arg)
        if not (#arg == 36 and arg:match("^[%x%-]+$")) then return "that is not a Job ID" end
        saveSettings()
        -- delayed so this reply can still be uploaded
        task.delay(4, function()
            if not current() then return end
            local ok, err = pcall(TeleportService.TeleportToPlaceInstance, TeleportService,
                Config.PlaceId, arg, Players.LocalPlayer)
            if not ok then log("join failed:", tostring(err)) end
        end)
        return "joining in a few seconds"
    end
end
task.spawn(Bridge.run)
do -- !rejoin on: after a disconnect message, join the game again (autoexec restarts the script)
    local ok, gui = pcall(function() return game:GetService("GuiService") end)
    if ok and gui then
        pcall(function()
            conns[#conns + 1] = gui.ErrorMessageChanged:Connect(function()
                if not (current() and S.autoRejoin) then return end
                log("disconnected, rejoining in 10 s")
                task.wait(10)
                pcall(TeleportService.Teleport, TeleportService, Config.PlaceId, Players.LocalPlayer)
            end)
        end)
    end
end

task.spawn(function()
    Trace.mark("settle wait")
    log("main loop started")
    task.wait(S.turbo and Config.TurboSettleSeconds or Config.SettleSeconds)
    if not current() then log("main loop exits: a newer copy took over") return end
    log("settle done, first scan")
    serverEnteredAt = os.clock()
    -- an error here must not kill the main loop
    local okFirst, firstErr = pcall(function()
        local scanned = scanOnce()
        log("first scan returned", tostring(scanned))
        Trace.mark("first scan: drawing list")
        refreshList()
        Trace.mark("first scan: tokens")
        if scanned then updateTokensLabel(getTokens()) end
    end)
    if not okFirst then log("first scan error:", tostring(firstErr)) end
    setStatus(S.running and "Resumed after hop" or "Ready. Add items to the queue, then press Start.")
    if S.running then setBanner("Scanning this server...", "idle") end
    log("entering scan loop")
    while current() do
        Trace.mark(S.running and "loop: running" or "loop: idle")
        if hopNow then
            hopNow = false
            doHop(true)
            serverEnteredAt = os.clock()
        elseif S.running then
            local okStep, result = pcall(autoStep)
            if not okStep then
                setStatus("autoStep error: " .. tostring(result))
                Bridge.scanError = tostring(result):sub(1, 150)
                result = "idle"
            end
            if result == "hop" and S.running and boothHolding and boothHolding() then
                setStatus("Holding this server: an armed booth target is here")
            elseif result == "hop" and S.running then
                doHop(false)
                serverEnteredAt = os.clock()
            end
        end
        Trace.mark("loop: between scans")
        task.wait(S.turbo and Config.TurboScanInterval or Config.ScanInterval)
    end
    log("scan loop ended: a newer copy took over or the window was closed")
end)
end

buildGui()
