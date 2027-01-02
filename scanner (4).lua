-- scanner.lua : booth scanner only. Reads booth listings, posts under-RAP ones to bot.py, hops.
-- It contains no purchase code.

local Config = {
    PlaceId = 16581637217,
    -- needed to restart after a hop when scanner.lua is not in the executor's workspace folder:
    -- paste the raw GitHub link of this file between the quotes
    ScriptUrl = "",
    BuyTypes = { Sword = true, Emote = true, Explosion = true },
    SeedVisitedJobIds = {},

    ScanInterval = 2, TurboScanInterval = 1,
    SettleSeconds = 4, TurboSettleSeconds = 1,
    ReadyGraceSeconds = 2, TurboGraceSeconds = 0.5,
    TurboMinSeconds = 3, TurboStableSeconds = 2,
    StaySeconds = 8,
    LoadTimeoutSeconds = 45,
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

    ToggleKey = Enum.KeyCode.RightShift,
    MaxLogLines = 150,
    VisitedFile = "autobuy_visited.json",
    SettingsFile = "scanner_settings.json",
    LogFile = "scanner_log.txt",
    ScriptFile = "scanner.lua",
    RapHistoryFile = "autobuy_rap.json",
    RapAlertWindowSeconds = 3600,
    RapHoldSeconds = 21600,
    MaxQueueItems = 3000,

    -- autobuy
    BuysPerScan = 3,          -- buy attempts per scan, like autobuy.lua's MaxTriesPerScan
    BuyRetries = 3,           -- failed tries on one listing before it is skipped
    BuyPauseSeconds = 1,      -- wait after each buy attempt

    -- price store and value suggestions
    PriceFile = "scanner_prices.json",
    MaxPriceItems = 1500,     -- items tracked, least recently seen dropped first
    MaxPricePoints = 16,      -- distinct prices kept per item
    PriceDecayAt = 200,       -- counts are halved past this total, so old prices fade
    SuggestMinRepeats = 4,    -- a price must be seen this many times
    SuggestMinShare = 0.3,    -- and be at least this share of all sightings of the item
    SuggestMinDiffPct = 10,   -- and differ this much from the value in use
    ImportFile = "scanner_import.txt",
}

local Players = game:GetService("Players")
local TeleportService = game:GetService("TeleportService")
local HttpService = game:GetService("HttpService")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local StarterGui = game:GetService("StarterGui")
local UserInputService = game:GetService("UserInputService")

local env = (getgenv and getgenv()) or _G

-- Autoexec and queue_on_teleport can both start this script on the same join. Only the first copy may boot.
-- Must stay above every yield. A manual re-run is allowed again after DuplicateWindowSeconds.
local DuplicateWindowSeconds = 60
if env.WrenchScannerBoot and env.WrenchScannerBoot.job == game.JobId
    and os.time() - env.WrenchScannerBoot.at < DuplicateWindowSeconds then
    print("[scanner] already starting or running in this server, duplicate copy exits")
    return
end
env.WrenchScannerBoot = { job = game.JobId, at = os.time() }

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
local function current() return alive and env.WrenchScannerRun == runId end

local conns = {}
local toastFn -- assigned once the GUI exists

-- Logging and status -----------------------------------------------------------

local logLines, logCounter = {}, 0
local onLogLine -- assigned once the GUI exists

local function log(...)
    local parts = table.pack(...)
    for i = 1, parts.n do parts[i] = tostring(parts[i]) end
    local text = table.concat(parts, " ")
    local line = "[scanner] " .. text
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
        StarterGui:SetCore("SendNotification", { Title = "scanner", Text = text, Duration = 6 })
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

-- Settings ------------------------------------------------------------------------
local S = {
    running = true, turbo = true, closed = false,
    staySeconds = Config.StaySeconds, hopStart = Config.HopStart, hopFloor = Config.HopFloor,
    botUrl = "", botKey = "",
    dealsOn = true, dealMinPct = 0, dealMaxPrice = 0, dealTypes = {},
    allUnder = false, -- also post and buy listings whose RAP is outside every range (at least dealMinPct under RAP)
    bands = {
        { min = "100", max = "500", pct = "50" }, { min = "500", max = "1k", pct = "25" },
        { min = "", max = "", pct = "" }, { min = "", max = "", pct = "" },
    },
    overrides = {}, muted = {}, statDeals = 0, statHops = 0,
    alertPct = 20, protectPct = 25,
    autoBuy = false, statBought = 0, dismissed = {},
}
local settingsLocked = false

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

local function loadSettings()
    if not (isfile and readfile) then return end
    local d, seen
    for _ = 1, 5 do
        d, seen = readSettings()
        if d then break end
        if not seen then break end
        task.wait(0.5)
    end
    if not d and seen then
        settingsLocked = true
        log("WARNING: settings file is unreadable, leaving it untouched.")
        return
    end
    local first = not d
    if first then
        -- first run: borrow the bot address, key, ranges, overrides and mutes from autobuy, if it was used here
        local path = "autobuy_settings_" .. tostring(Players.LocalPlayer.UserId) .. ".json"
        local ok, old = pcall(function() return HttpService:JSONDecode(readfile(path)) end)
        d = ok and type(old) == "table" and old or {}
    end
    local keys = { "botUrl", "botKey", "dealsOn", "dealMinPct", "dealMaxPrice", "dealTypes", "allUnder", "overrides", "muted",
        "alertPct", "protectPct", "hopStart", "hopFloor" }
    if not first then
        for _, k in ipairs({ "running", "turbo", "closed", "staySeconds", "statDeals", "statHops", "itemRules",
            "ignoreSellers", "watchList", "autoRejoin", "autoBuy", "statBought", "dismissed", "dailyCap", "tokenFloor" }) do
            keys[#keys + 1] = k
        end
    end
    for _, k in ipairs(keys) do
        if d[k] ~= nil and (S[k] == nil or type(d[k]) == type(S[k])) then S[k] = d[k] end
    end
    -- the daily spend must survive hops, or the daily cap would reset with every new server
    if type(d.spentDay) == "string" and type(d.spent) == "number" then S.spentDay, S.spent = d.spentDay, d.spent end
    if type(d.bands) == "table" then
        for i = 1, 4 do
            local b = d.bands[i]
            if type(b) == "table" and type(b.min) == "string" and type(b.max) == "string" and type(b.pct) == "string" then
                S.bands[i] = { min = b.min, max = b.max, pct = b.pct }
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
local Prices = { data = {}, count = 0, dirty = false, savedAt = 0, seen = {}, seenCount = 0, locked = false }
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

local function isMuted(typ, name)
    return S.muted[typ .. "|" .. name] == true
end

local Discord = { send = function() end }
local Alerts = { changed = true, add = function() end }
function Alerts.mute(typ, name) S.muted[typ .. "|" .. name] = true saveSettings() end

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
local function pruneVisited(visited, now, ttl)
    for id, at in pairs(visited) do
        if type(at) ~= "number" or now - at >= ttl then visited[id] = nil end
    end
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
local Trace = { build = "scanner-4", stage = "starting", at = os.clock() }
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

-- loaded enough to read booths
local function gameReady()
    local lp = Players.LocalPlayer
    local char = lp.Character
    if not (char and char:FindFirstChild("HumanoidRootPart")) then return false, "character" end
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
    -- outside every range: with allUnder on any listing below RAP counts (dealMinPct still applies), otherwise none
    return S.allUnder and 0 or nil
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
    if not Bridge.enabled() then return end
    if Bridge.syncing then
        -- a request that never returns must not silence this scanner for the rest of the server
        if os.clock() - Bridge.syncStart < 20 then return end
        log("bot bridge: upload stuck for 20 s, trying again")
    end
    Bridge.syncing, Bridge.syncStart = true, os.clock()
    local mine = Bridge.syncStart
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
    if Bridge.syncStart == mine then Bridge.syncing = false end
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
        if not bands and S.allUnder then bands, problem = {}, nil end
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
                and (S.dealMaxPrice == 0 or l.price <= S.dealMaxPrice) and l.ownerId ~= myId and not Bridge.sent[key] then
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
            task.spawn(Bridge.sync) -- on its own thread, so a hung request cannot stop this loop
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
    Prices.save(true)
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

-- Prices, Discord import and autobuy ------------------------------------------------

local function commas(n)
    local s, k = tostring(math.floor(n + 0.5)), nil
    repeat s, k = s:gsub("^(-?%d+)(%d%d%d)", "%1,%2") until k == 0
    return s
end

-- Price store. data[key] = { t = last seen, p = { ["1200"] = times seen } } per "Type|Name".
-- pure: records one price, keeps at most maxPoints distinct prices (rarest dropped), halves counts past decayAt
function Prices.add(entry, price, now, maxPoints, decayAt)
    local ps, p = tostring(price), entry.p
    entry.t = now
    if p[ps] then
        p[ps] += 1
    else
        local distinct, rarest, rarestCount = 0, nil, math.huge
        for k, c in pairs(p) do
            distinct += 1
            if c < rarestCount or (c == rarestCount and rarest and (tonumber(k) or 0) > (tonumber(rarest) or 0)) then
                rarest, rarestCount = k, c
            end
        end
        if distinct >= maxPoints and rarest then p[rarest] = nil end
        p[ps] = 1
    end
    local total = 0
    for _, c in pairs(p) do total += c end
    if total > decayAt then
        for k, c in pairs(p) do
            local half = math.floor(c / 2)
            p[k] = half > 0 and half or nil
        end
    end
end

-- pure: most common price, its count and the total count. Ties go to the lower price.
function Prices.mode(entry)
    local bestPrice, bestCount, total = nil, 0, 0
    for ps, c in pairs(entry.p) do
        local price = tonumber(ps)
        if price and type(c) == "number" and c > 0 then
            total += c
            if c > bestCount or (c == bestCount and bestPrice and price < bestPrice) then bestPrice, bestCount = price, c end
        end
    end
    return bestPrice, bestCount, total
end

-- pure: the recurring price when it is seen often enough and differs enough from `current`, else nil
function Prices.suggest(entry, current, minRepeats, minShare, minDiffPct)
    if type(entry) ~= "table" or type(entry.p) ~= "table" or type(current) ~= "number" or current <= 0 then return nil end
    local price, count, total = Prices.mode(entry)
    if not price or count < minRepeats or count / total < minShare then return nil end
    local diff = (price - current) / current * 100
    if math.abs(diff) < minDiffPct then return nil end
    return price, diff, count, total
end

function Prices.load()
    if not (isfile and readfile) then return end
    local seen = false
    for _, path in ipairs({ Config.PriceFile, Config.PriceFile .. ".bak" }) do
        if isfile(path) then
            seen = true
            local ok, d = pcall(function() return HttpService:JSONDecode(readfile(path)) end)
            if ok and type(d) == "table" then
                for key, e in pairs(d) do
                    if type(key) == "string" and type(e) == "table" and type(e.t) == "number" and type(e.p) == "table" then
                        local p = {}
                        for ps, c in pairs(e.p) do
                            if type(ps) == "string" and tonumber(ps) and type(c) == "number" and c > 0 then p[ps] = c end
                        end
                        Prices.data[key] = { t = e.t, p = p }
                        Prices.count += 1
                    end
                end
                return
            end
        end
    end
    if seen then
        Prices.locked = true
        log("WARNING: " .. Config.PriceFile .. " is unreadable, leaving it untouched and not recording prices.")
    end
end

function Prices.save(force)
    if not writefile or Prices.locked or not Prices.dirty or (not force and os.time() - Prices.savedAt < 20) then return end
    local ok, data = pcall(HttpService.JSONEncode, HttpService, Prices.data)
    if not ok then return end
    -- two copies, like the settings: a write cut off by a teleport damages at most one
    if pcall(writefile, Config.PriceFile, data) then
        pcall(writefile, Config.PriceFile .. ".bak", data)
        Prices.dirty, Prices.savedAt = false, os.time()
    end
end

function Prices.evict()
    local oldestKey, oldest
    for key, e in pairs(Prices.data) do
        if not oldest or e.t < oldest then oldestKey, oldest = key, e.t end
    end
    if oldestKey then Prices.data[oldestKey] = nil Prices.count -= 1 end
end

-- one observation per seller, item and price in this server; other people's listings only
function Prices.see(listings)
    if not current() or Prices.locked then return end
    local now, myId = os.time(), Players.LocalPlayer.UserId
    for _, l in ipairs(listings) do
        if Config.BuyTypes[l.type] and l.ownerId ~= myId then
            local once = tostring(l.ownerId) .. "|" .. l.type .. "|" .. l.name .. "|" .. tostring(l.price)
            if not Prices.seen[once] then
                if Prices.seenCount >= 20000 then Prices.seen, Prices.seenCount = {}, 0 end
                Prices.seen[once], Prices.seenCount = true, Prices.seenCount + 1
                local key = l.type .. "|" .. l.name
                local entry = Prices.data[key]
                if not entry then
                    if Prices.count >= Config.MaxPriceItems then Prices.evict() end
                    entry = { t = now, p = {} }
                    Prices.data[key], Prices.count = entry, Prices.count + 1
                end
                Prices.add(entry, l.price, now, Config.MaxPricePoints, Config.PriceDecayAt)
                Prices.dirty = true
            end
        end
    end
    Prices.save(false)
end

-- the value in use for an item: your override, else the last RAP this device knows
local function currentValue(typ, name)
    local key = typ .. "|" .. name
    if S.overrides[key] then return S.overrides[key], "your value" end
    local hit = Rap.cache[key]
    if hit and hit.value then return hit.value, "RAP" end
    local ref = RapWatch.history[key]
    if type(ref) == "table" and type(ref.v) == "number" and ref.v > 0 then return ref.v, "RAP" end
    return nil
end

function Prices.suggestions()
    local out = {}
    for key, entry in pairs(Prices.data) do
        local typ, name = key:match("^(.-)|(.*)$")
        if typ and Config.BuyTypes[typ] and not isMuted(typ, name) then
            local cur, src = currentValue(typ, name)
            local price, diff, count, total = Prices.suggest(entry, cur, Config.SuggestMinRepeats,
                Config.SuggestMinShare, Config.SuggestMinDiffPct)
            if price and S.dismissed[key] ~= price then
                out[#out + 1] = { key = key, type = typ, name = name, current = cur, source = src,
                    price = price, diff = diff, count = count, total = total }
            end
        end
    end
    table.sort(out, function(a, b)
        if a.count ~= b.count then return a.count > b.count end
        if math.abs(a.diff) ~= math.abs(b.diff) then return math.abs(a.diff) > math.abs(b.diff) end
        return a.key < b.key
    end)
    return out
end

function Prices.apply(s)
    S.overrides[s.key], S.dismissed[s.key] = s.price, nil
    Bridge.sent = {}
    saveSettings()
end

function Prices.dismiss(s)
    S.dismissed[s.key] = s.price
    saveSettings()
end

-- Import pasted Discord text (/plist, /overridelist, or any list of item names) ---------
local Import = {}
local TYPE_WORDS = { sword = "Sword", swords = "Sword", emote = "Emote", emotes = "Emote",
    explosion = "Explosion", explosions = "Explosion" }
local VALUE_PATTERNS = {
    "^(.-)%s*[:=]%s*(%d[%d%.,]*[kKmM]?)%s*%a*$",
    "^(.-)%s+%-+>?%s+(%d[%d%.,]*[kKmM]?)%s*%a*$",
    "^(.-)%s*→%s*(%d[%d%.,]*[kKmM]?)%s*%a*$",
}

-- pure: one pasted line without Discord markdown, bullets, numbering, custom emoji or trailing emoji
function Import.clean(line)
    local s = line:gsub("<a?:%w+:%d+>", ""):gsub("[%*`~]", "")
    s = s:gsub("^%s*%[(%a+)%]%s*", "%1: ")
    s = s:gsub("^%s*>+%s*", ""):gsub("^%s*•%s*", ""):gsub("^%s*%d+[%.%)]%s+", "")
    s = s:gsub("^[^%w]+", ""):gsub("%s*[\128-\255]+$", ""):gsub("[%s%.:,;]+$", ""):gsub("%s+", " ")
    return s
end

-- pure: lowercase name or title -> list of catalog entries
function Import.index(catalog)
    local idx = {}
    for _, c in ipairs(catalog) do
        for _, label in ipairs({ c.name, c.display }) do
            local k = label:lower()
            local list = idx[k]
            if not list then list = {} idx[k] = list end
            if list[#list] ~= c then list[#list + 1] = c end
        end
    end
    return idx
end

-- pure: exact name, or "Type|Name" / "Type: Name" / "Type - Name"; nil when unknown
function Import.resolve(idx, text)
    local low = text:lower()
    if idx[low] then return idx[low] end
    local word, rest = low:match("^(%a+)%s*[:|]%s*(.+)$")
    local typ = word and TYPE_WORDS[word]
    if not typ then
        word, rest = low:match("^(%a+)%s+%-%s+(.+)$")
        typ = word and TYPE_WORDS[word]
    end
    local list = typ and idx[rest]
    if not list then return nil end
    local out = {}
    for _, c in ipairs(list) do
        if c.type == typ then out[#out + 1] = c end
    end
    return #out > 0 and out or nil
end

-- pure: mode "mutes" (names) or "values" ("name: 1500", "name - 1.5k", "name → 2k").
-- returns { {c = catalog entry, value = number or nil} }, { unrecognised lines }
function Import.parse(raw, catalog, mode)
    local idx = Import.index(catalog)
    local found, missed, seen = {}, {}, {}
    local function take(list, value)
        for _, c in ipairs(list) do
            local key = c.type .. "|" .. c.name
            if not seen[key] then
                seen[key] = true
                found[#found + 1] = { c = c, value = value }
            end
        end
    end
    for line in (raw .. "\n"):gmatch("(.-)\r?\n") do
        local s = Import.clean(line)
        if s ~= "" then
            if mode == "values" then
                local done = false
                for _, pattern in ipairs(VALUE_PATTERNS) do
                    local name, amount = s:match(pattern)
                    local value = amount and parseAmount(amount)
                    local hit = name and value and value > 0 and value < math.huge and Import.resolve(idx, Import.clean(name))
                    if hit then take(hit, value) done = true break end
                end
                if not done then missed[#missed + 1] = s end
            else
                local hit = Import.resolve(idx, s)
                if hit then
                    take(hit)
                elseif s:find("[,;]") or s:find("•", 1, true) then
                    for piece in (s:gsub("•", ";")):gmatch("[^,;]+") do
                        local p = Import.clean(piece)
                        local h = p ~= "" and Import.resolve(idx, p)
                        if h then take(h) elseif p ~= "" then missed[#missed + 1] = p end
                    end
                else
                    missed[#missed + 1] = s
                end
            end
        end
    end
    return found, missed
end

function Import.apply(raw, mode)
    if #raw > 200000 then return "text too long (limit 200000 characters)" end
    local catalog = getCatalog()
    if #catalog == 0 then return "item catalog not reachable in this server" end
    local found, missed = Import.parse(raw, catalog, mode)
    for _, f in ipairs(found) do
        local key = f.c.type .. "|" .. f.c.name
        if mode == "values" then S.overrides[key] = f.value else S.muted[key] = true end
    end
    if #found > 0 then
        Alerts.changed, Bridge.sent = true, {}
        saveSettings()
    end
    if #missed > 0 then
        local first = {}
        for i = 1, math.min(5, #missed) do first[i] = missed[i] end
        log("import: not recognised:", table.concat(first, " / "), #missed > 5 and ("(+" .. (#missed - 5) .. " more)") or "")
    end
    local label = mode == "values" and "values set for" or "muted"
    return ("%s %d items, %d lines not recognised"):format(label, #found, #missed)
end

-- Autobuy: buys exactly what would be posted as a deal (same ranges, per-item rules, overrides, RAP protection) -----
local AutoBuy = { done = {}, fails = {}, lastNote = nil, rapPending = false }

function AutoBuy.note(text)
    if text ~= AutoBuy.lastNote then
        AutoBuy.lastNote = text
        log("autobuy:", text)
    end
end

-- Same call autobuy.lua uses, BoothController.PurchaseListing(owner, listingId)
local function buyViaGame(owner, listingId)
    local api = require(ReplicatedStorage.Controllers.Booth.BoothController)
    if type(api) ~= "table" or type(api.PurchaseListing) ~= "function" then
        error("BoothController.PurchaseListing not reachable")
    end
    return api:PurchaseListing(owner, listingId)
end

-- deals in this server, biggest gap under RAP first
function AutoBuy.pick(listings, bands)
    local myId = Players.LocalPlayer.UserId
    local picks = {}
    AutoBuy.rapPending = false
    for _, l in ipairs(listings) do
        local key = tostring(l.ownerId) .. ":" .. l.id
        if Config.BuyTypes[l.type] and S.dealTypes[l.type] ~= false and l.ownerId ~= myId
            and (S.dealMaxPrice == 0 or l.price <= S.dealMaxPrice)
            and not AutoBuy.done[key] and (AutoBuy.fails[key] or 0) < Config.BuyRetries
            and not isMuted(l.type, l.name) then
            local owner = Players:GetPlayerByUserId(l.ownerId)
            if owner and not Rules.ignored(owner.Name) then
                local override = S.overrides[l.type .. "|" .. l.name]
                local rap = override or Rap.get(l.type, l.name, 1)
                if rap then
                    if not override then rap = RapWatch.safe(l.type, l.name, rap) end
                    local need = Rules.byName(S.itemRules or {}, l.name, displayName(l.type, l.name)) or bandPct(bands, rap)
                    if need and l.price < rap and (rap - l.price) / rap * 100 >= math.max(need, S.dealMinPct) then
                        picks[#picks + 1] = { l = l, owner = owner, key = key, rap = rap }
                    end
                else
                    AutoBuy.rapPending = true
                    if Rap.stalledUntil > os.clock() then break end
                end
            end
        end
    end
    table.sort(picks, function(a, b) return (a.rap - a.l.price) > (b.rap - b.l.price) end)
    return picks
end

function AutoBuy.tick(listings)
    if not (S.autoBuy and S.running and current()) then return end
    local bands, problem = parseBands(S.bands)
    if not bands and S.allUnder then bands, problem = {}, nil end
    if not bands then AutoBuy.note("paused: " .. problem) return end
    local tokens = getTokens()
    if tokens == nil then return end
    local tried = 0
    for _, p in ipairs(AutoBuy.pick(listings, bands)) do
        if tried >= Config.BuysPerScan or not (S.autoBuy and S.running and current()) then break end
        local l = p.l
        local name = displayName(l.type, l.name)
        local block = Rules.blocked(l.price, tokens)
        if block then
            AutoBuy.note(("%s not bought, %s stops it"):format(name, block))
        elseif l.price > tokens then
            AutoBuy.note(("%s costs %s, you have %s"):format(name, commas(l.price), commas(tokens)))
        else
            tried += 1
            local ok, a, b = pcall(buyViaGame, p.owner, l.id)
            if ok and a then
                AutoBuy.done[p.key] = true
                S.spent = Rules.spentToday() + l.price
                S.statBought += 1
                saveSettings()
                local text = ("Bought %s for %s (RAP %s)"):format(name, commas(l.price), commas(p.rap))
                log(text)
                notify(text, "good")
                if Bridge.enabled() then
                    Bridge.push({ kind = "bought", target = l.type .. "|" .. l.name, item = name, type = l.type,
                        price = l.price, rap = p.rap, seller = p.owner.Name, job = game.JobId })
                    task.spawn(Bridge.sync)
                end
                tokens = getTokens() or (tokens - l.price)
            else
                AutoBuy.fails[p.key] = (AutoBuy.fails[p.key] or 0) + 1
                log(("autobuy: buy failed (%d/%d) %s: %s"):format(AutoBuy.fails[p.key], Config.BuyRetries,
                    name, tostring(ok and b or a)))
            end
            task.wait(Config.BuyPauseSeconds)
        end
    end
end

Prices.load()

-- Scanner ---------------------------------------------------------------------------
if not game:IsLoaded() then game.Loaded:Wait() end
local queuedRun = env.WrenchScannerQueued == true
env.WrenchScannerQueued = false
loadSettings()
if queuedRun and S.closed then log("window was closed, not restarting") return end
if game.PlaceId ~= Config.PlaceId then log("wrong PlaceId", game.PlaceId, "- stopping") return end
env.WrenchScannerRun = runId
S.closed = false
saveSettings()
visited[game.JobId] = os.time()
saveVisited(visited)

local queueTeleport = queue_on_teleport or queueonteleport or (syn and syn.queue_on_teleport)
if queueTeleport then
    local load
    if readfile and isfile and isfile(Config.ScriptFile) then
        load = ("loadstring(readfile(%q))()"):format(Config.ScriptFile)
    elseif Config.ScriptUrl ~= "" then
        load = ("loadstring(game:HttpGet(%q))()"):format(Config.ScriptUrl)
    end
    if load then
        pcall(queueTeleport, "pcall(function() local e=(getgenv and getgenv()) or _G e.WrenchScannerQueued=true " .. load .. " end)")
    else
        log("WARNING: put scanner.lua in the workspace folder or set ScriptUrl, or it will not survive hops")
    end
else
    log("WARNING: queue_on_teleport missing, the scanner will not survive hops")
end

conns[#conns + 1] = TeleportService.TeleportInitFailed:Connect(function(_, result, msg)
    log("teleport failed:", tostring(result), tostring(msg))
    hop.pending = nil
end)

local lastListings = {}
local serverEnteredAt, readySince, waitStart = os.clock(), nil, nil
local stableCount, stableAt = -1, 0

local function scanOnce()
    local rep, why = getBoothRep()
    if not rep then Bridge.scanError = why return false end
    local ok, data = pcall(function() return rep.Data end)
    if not ok or type(data) ~= "table" then Bridge.scanError = "booth data not readable" return false end
    lastListings, Bridge.scanError = collectListings(data), nil
    return true
end

local function leaveReady()
    local now = os.clock()
    local elapsed = now - serverEnteredAt
    if elapsed >= S.staySeconds then return true end
    if not S.turbo then return false end
    local n = #lastListings
    if n ~= stableCount then stableCount, stableAt = n, now end
    if n == 0 or Bridge.reporting then return false end
    if S.autoBuy and AutoBuy.rapPending and elapsed < Config.TurboMinSeconds * 2 then return false end
    if Bridge.enabled() and Bridge.counts and Bridge.counts.noRap > 0 and elapsed < Config.TurboMinSeconds * 2 then return false end
    return elapsed >= Config.TurboMinSeconds and now - stableAt >= Config.TurboStableSeconds
end

local function step()
    local ready, missing = gameReady()
    if not ready then
        readySince = nil
        waitStart = waitStart or os.clock()
        serverEnteredAt = os.clock()
        setStatus("Waiting for the game to load (" .. missing .. ")")
        if os.clock() - waitStart > Config.LoadTimeoutSeconds then waitStart = nil return "hop" end
        return
    end
    waitStart = nil
    if not readySince then readySince, serverEnteredAt = os.clock(), os.clock() end
    if os.clock() - readySince < (S.turbo and Config.TurboGraceSeconds or Config.ReadyGraceSeconds) then return end
    if not scanOnce() then
        setStatus("No booth data here")
        return os.clock() - serverEnteredAt >= S.staySeconds and "hop" or nil
    end
    setStatus(("Scanning: %d listings"):format(#lastListings))
    local okP, errP = pcall(Prices.see, lastListings)
    if not okP then AutoBuy.note("price store error: " .. tostring(errP):sub(1, 120)) end
    local okB, errB = pcall(AutoBuy.tick, lastListings)
    if not okB then AutoBuy.note("error: " .. tostring(errB):sub(1, 120)) end
    if leaveReady() then return "hop" end
end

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
        return { snipe = true, error = Bridge.scanError, device = Players.LocalPlayer.Name, target = hop.pending,
            running = S.running, tokens = tostring(getTokens() or "?"), queue = 0,
            players = #Players:GetPlayers(), job = game.JobId, checked = Bridge.checked or 0 }
    end
    h.listings = function() return lastListings end
    h.start = function() S.running = true saveSettings() return "scanning" end
    h.stop = function() S.running = false saveSettings() return "stopped" end
    h.snipe = function(arg)
        if arg:lower() == "on" then return h.start() end
        if arg:lower() == "off" then return h.stop() end
        return "use on or off"
    end
    h.hop = function() hopNow = true return "hopping" end
    for _, name in ipairs({ "add", "remove", "queue" }) do
        h[name] = function() return "scanner only: it has no buy queue" end
    end
    h.mute = function(arg)
        local found = findItems(arg)
        for _, c in ipairs(found) do Alerts.mute(c.type, c.name) end
        return #found > 0 and ("muted " .. arg) or ("no item named " .. arg)
    end
    h.mutebulk = function(arg) -- many at once, "Type|name;Type|name"
        local wanted, count = {}, 0
        for part in arg:gmatch("[^;]+") do wanted[part:lower()] = true end
        for _, c in ipairs(getCatalog()) do
            if wanted[(c.type .. "|" .. c.name):lower()] or wanted[(c.type .. "|" .. c.display):lower()] then
                S.muted[c.type .. "|" .. c.name] = true
                count += 1
            end
        end
        Alerts.changed = true
        saveSettings()
        return ("muted %d items in game"):format(count)
    end
    h.unmutebulk = function(arg)
        local wanted, count = {}, 0
        for part in arg:gmatch("[^;]+") do wanted[part:lower()] = true end
        for _, c in ipairs(getCatalog()) do
            local key = c.type .. "|" .. c.name
            if S.muted[key] and (wanted[key:lower()] or wanted[(c.type .. "|" .. c.display):lower()]) then
                S.muted[key] = nil
                count += 1
            end
        end
        Alerts.changed = true
        saveSettings()
        return ("unmuted %d items in game"):format(count)
    end
    h.unmute = function(arg)
        local found = findItems(arg)
        for _, c in ipairs(found) do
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
    h.allunder = function(arg)
        arg = arg:lower()
        if arg ~= "" and arg ~= "on" and arg ~= "off" then return "use on or off" end
        if arg ~= "" then
            S.allUnder, Bridge.sent, Bridge.counts = arg == "on", {}, nil -- look at this server's listings again
            saveSettings()
        end
        return S.allUnder and ("all under RAP is on, at least %s%% under RAP, ranges only set the percent inside them"):format(tostring(S.dealMinPct))
            or "all under RAP is off, only items inside your ranges"
    end
    h.turbo = function(arg)
        if arg == "on" or arg == "off" then S.turbo = arg == "on" saveSettings() end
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
        return ("%d muted in game: %s"):format(#out, table.concat(out, ", "))
    end
    h.stats = function()
        return ("servers hopped %d, deals sent %d, servers visited recently %d | this server: %s"):format(
            S.statHops, S.statDeals, freshVisitedCount(), Bridge.lastReport or "nothing checked yet (posts off, or no scan)")
    end
    h.settings = function()
        return ("snipe %s | ranges %s | all under %s | %s | max price %s | stay %d s | min under %s%%"):format(
            S.running and "on" or "off", h.ranges(""), S.allUnder and "on" or "off", h.types(""), tostring(S.dealMaxPrice), S.staySeconds,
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
-- Window ----------------------------------------------------------------------------
local function make(class, props, parent)
    local i = Instance.new(class)
    for k, v in pairs(props) do i[k] = v end
    i.Parent = parent
    return i
end
local rgb = Color3.fromRGB
local host = (gethui and gethui()) or game:GetService("CoreGui")
local old = host:FindFirstChild("WrenchScanner")
if old then old:Destroy() end
local screen = make("ScreenGui", { Name = "WrenchScanner", ResetOnSpawn = false }, host)
local main = make("Frame", { Position = UDim2.fromOffset(12, 60), Size = UDim2.fromOffset(300, 280), BackgroundColor3 = rgb(8, 8, 30),
    BorderSizePixel = 0, Active = true, Draggable = true }, screen)
make("UICorner", { CornerRadius = UDim.new(0, 12) }, main)
make("UIStroke", { Color = rgb(255, 204, 64), Thickness = 2 }, main)
local function text(y, h, value, size, color)
    return make("TextLabel", { Position = UDim2.fromOffset(12, y), Size = UDim2.fromOffset(276, h), BackgroundTransparency = 1,
        Text = value, TextSize = size or 12, TextColor3 = color or rgb(255, 248, 228), Font = Enum.Font.GothamMedium,
        TextXAlignment = Enum.TextXAlignment.Left, TextWrapped = true }, main)
end
local function control(class, x, y, w, value)
    local b = make(class, { Position = UDim2.fromOffset(x, y), Size = UDim2.fromOffset(w, 30), BackgroundColor3 = rgb(34, 30, 76),
        BorderSizePixel = 0, Text = value, TextSize = 12, TextColor3 = rgb(255, 248, 228), Font = Enum.Font.GothamBold,
        TextTruncate = Enum.TextTruncate.AtEnd }, main)
    make("UICorner", { CornerRadius = UDim.new(0, 8) }, b)
    return b
end
text(8, 20, "\u{1F386} scanner 2027 \u{1F942}", 15, rgb(255, 204, 64))
local urlBox = control("TextBox", 12, 34, 276, S.botUrl)
urlBox.PlaceholderText, urlBox.ClearTextOnFocus = "bot URL (https://...trycloudflare.com)", false
local keyBox = control("TextBox", 12, 68, 276, "")
keyBox.PlaceholderText, keyBox.ClearTextOnFocus = S.botKey ~= "" and "bridge key saved" or "bridge key", false
local runBtn = control("TextButton", 12, 104, 88, "")
local hopBtn = control("TextButton", 106, 104, 88, "Hop now")
local turboBtn = control("TextButton", 200, 104, 88, "")
local autoBtn = control("TextButton", 12, 140, 134, "")
local toolsBtn = control("TextButton", 154, 140, 134, "Tools")
statusLabel = text(178, 32, lastStatus)
local botLine = text(212, 30, "", 11, rgb(190, 180, 214))
local countLine = text(244, 30, "", 11, rgb(190, 180, 214))
urlBox.FocusLost:Connect(function()
    S.botUrl = urlBox.Text:match("^%s*(.-)%s*$")
    saveSettings()
end)
keyBox.FocusLost:Connect(function()
    local v = keyBox.Text:match("^%s*(.-)%s*$")
    if v ~= "" then S.botKey, keyBox.Text, keyBox.PlaceholderText = v, "", "bridge key saved" saveSettings() end
end)
runBtn.MouseButton1Click:Connect(function() S.running = not S.running saveSettings() end)
hopBtn.MouseButton1Click:Connect(function() hopNow = true end)
turboBtn.MouseButton1Click:Connect(function() S.turbo = not S.turbo saveSettings() end)
-- Tools panel: value suggestions and Discord import, drawn beside the main window
local gold = rgb(255, 204, 64)
local panel = make("Frame", { Position = UDim2.fromOffset(308, 0), Size = UDim2.fromOffset(300, 280), BackgroundColor3 = rgb(8, 8, 30),
    BorderSizePixel = 0, Visible = false }, main)
make("UICorner", { CornerRadius = UDim.new(0, 12) }, panel)
make("UIStroke", { Color = gold, Thickness = 2 }, panel)
local function ptext(y, h, value, size, color)
    return make("TextLabel", { Position = UDim2.fromOffset(12, y), Size = UDim2.fromOffset(276, h), BackgroundTransparency = 1,
        Text = value, TextSize = size or 12, TextColor3 = color or rgb(255, 248, 228), Font = Enum.Font.GothamMedium,
        TextXAlignment = Enum.TextXAlignment.Left, TextYAlignment = Enum.TextYAlignment.Top, TextWrapped = true }, panel)
end
local function pbutton(x, y, w, value)
    local b = make("TextButton", { Position = UDim2.fromOffset(x, y), Size = UDim2.fromOffset(w, 30), BackgroundColor3 = rgb(34, 30, 76),
        BorderSizePixel = 0, Text = value, TextSize = 12, TextColor3 = rgb(255, 248, 228), Font = Enum.Font.GothamBold }, panel)
    make("UICorner", { CornerRadius = UDim.new(0, 8) }, b)
    return b
end
ptext(8, 20, "value suggestions", 14, gold)
local sugText = ptext(32, 56, "")
local applyBtn, skipBtn, nextBtn = pbutton(12, 90, 88, "Apply"), pbutton(106, 90, 88, "Skip"), pbutton(200, 90, 88, "Next")
ptext(128, 18, "import from Discord", 14, gold)
local importBox = make("TextBox", { Position = UDim2.fromOffset(12, 150), Size = UDim2.fromOffset(276, 68), BackgroundColor3 = rgb(34, 30, 76),
    BorderSizePixel = 0, Text = "", PlaceholderText = "paste /plist or /overridelist text here, or use File", TextSize = 11,
    TextColor3 = rgb(255, 248, 228), Font = Enum.Font.Gotham, MultiLine = true, ClearTextOnFocus = false, TextWrapped = true,
    TextXAlignment = Enum.TextXAlignment.Left, TextYAlignment = Enum.TextYAlignment.Top, ClipsDescendants = true }, panel)
make("UICorner", { CornerRadius = UDim.new(0, 8) }, importBox)
local mutesBtn, valuesBtn, fileBtn = pbutton(12, 224, 88, "Add mutes"), pbutton(106, 224, 88, "Set values"), pbutton(200, 224, 88, "File")
local resultLabel = ptext(258, 18, "", 11, rgb(190, 180, 214))

local sugList, shown = {}, nil
local function indexOfShown()
    for i, s in ipairs(sugList) do
        if shown and s.key == shown.key then return i end
    end
end
local function showSuggestion(startAt)
    sugList = Prices.suggestions()
    local at = indexOfShown() or startAt or 1
    if at > #sugList then at = 1 end
    shown = sugList[at]
    if not shown then
        sugText.Text = ("no suggestions yet (%d items tracked)"):format(Prices.count)
        return
    end
    local pct = math.floor(math.abs(shown.diff) + 0.5)
    sugText.Text = ("%s\n%s value %s -> %s (%s%d%%), seen %d of %d times   [%d/%d]"):format(
        displayName(shown.type, shown.name), shown.source, commas(shown.current), commas(shown.price),
        shown.diff >= 0 and "+" or "-", pct, shown.count, shown.total, at, #sugList)
end
applyBtn.MouseButton1Click:Connect(function()
    if not shown then return end
    local at = indexOfShown() or 1
    Prices.apply(shown)
    resultLabel.Text = ("%s now valued at %s"):format(displayName(shown.type, shown.name), commas(shown.price))
    shown = nil
    showSuggestion(at)
end)
skipBtn.MouseButton1Click:Connect(function()
    if not shown then return end
    local at = indexOfShown() or 1
    Prices.dismiss(shown)
    shown = nil
    showSuggestion(at)
end)
nextBtn.MouseButton1Click:Connect(function()
    local at = indexOfShown() or 0
    shown = nil
    showSuggestion(at + 1)
end)
local function runImport(mode)
    if not importBox.Text:match("%S") then resultLabel.Text = "paste the Discord text first" return end
    resultLabel.Text = Import.apply(importBox.Text, mode)
    showSuggestion()
end
mutesBtn.MouseButton1Click:Connect(function() runImport("mutes") end)
valuesBtn.MouseButton1Click:Connect(function() runImport("values") end)
fileBtn.MouseButton1Click:Connect(function()
    if not (isfile and readfile and isfile(Config.ImportFile)) then
        resultLabel.Text = Config.ImportFile .. " not found in the workspace folder"
        return
    end
    local ok, data = pcall(readfile, Config.ImportFile)
    if ok and type(data) == "string" then
        importBox.Text = data
        resultLabel.Text = "file loaded, press Add mutes or Set values"
    else
        resultLabel.Text = "could not read " .. Config.ImportFile
    end
end)
toolsBtn.MouseButton1Click:Connect(function()
    panel.Visible = not panel.Visible
    if panel.Visible then showSuggestion() end
end)
autoBtn.MouseButton1Click:Connect(function()
    S.autoBuy = not S.autoBuy
    saveSettings()
    log("autobuy " .. (S.autoBuy and "on" or "off"))
end)

local closeBtn = control("TextButton", 258, 4, 30, "X")
closeBtn.MouseButton1Click:Connect(function()
    S.closed = true
    saveSettings()
    Prices.save(true)
    RapWatch.save(true)
    alive = false
    for _, c in ipairs(conns) do c:Disconnect() end
    screen:Destroy()
end)
conns[#conns + 1] = UserInputService.InputBegan:Connect(function(input, typing)
    if not typing and input.KeyCode == Config.ToggleKey then main.Visible = not main.Visible end
end)
task.spawn(function()
    local n = 0
    while current() do
        n += 1
        runBtn.Text = S.running and "STOP" or "START"
        turboBtn.Text = "Turbo " .. (S.turbo and "on" or "off")
        botLine.Text = "bot: " .. (Bridge.offReason() or Bridge.lastError or (Bridge.linked and "connected" or "connecting..."))
        countLine.Text = ("checked %d | deals %d | bought %d | hops %d"):format(Bridge.checked or 0, S.statDeals, S.statBought, S.statHops)
        autoBtn.Text = "Autobuy " .. (S.autoBuy and "ON" or "off")
        autoBtn.BackgroundColor3 = S.autoBuy and rgb(38, 120, 72) or rgb(34, 30, 76)
        if panel.Visible and n % 4 == 0 then pcall(showSuggestion) end
        task.wait(0.5)
    end
end)

log(("build %s, job %s"):format(Trace.build, game.JobId))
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
    task.wait(S.turbo and Config.TurboSettleSeconds or Config.SettleSeconds)
    serverEnteredAt = os.clock()
    while current() do
        if hopNow then
            hopNow = false
            doHop(true)
            serverEnteredAt = os.clock()
        elseif S.running then
            local ok, result = pcall(step)
            if not ok then
                setStatus("scan error: " .. tostring(result))
                Bridge.scanError = tostring(result):sub(1, 150)
            elseif result == "hop" and S.running then
                doHop(false)
                serverEnteredAt = os.clock()
            end
        else
            setStatus("Stopped")
        end
        task.wait(S.turbo and Config.TurboScanInterval or Config.ScanInterval)
    end
end)
