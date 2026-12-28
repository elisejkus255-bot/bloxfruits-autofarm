--[[
    Blox Fruits Autofarm — self-contained Luau script (executor-agnostic).
    Uses only: loadstring/getgenv, optional writefile/readfile, task, pcall, TweenService,
    RunService, VirtualUser, standard Roblox services and Blox Fruits remotes.
    Place IDs: 2753915549 (First Sea), 4442272183 (Second Sea), 7449423635 (Third Sea).
]]

local ALLOWED_PLACE_IDS = {
    [2753915549] = true, -- First Sea
    [4442272183] = true, -- Second Sea
    [7449423635] = true, -- Third Sea
}
if not ALLOWED_PLACE_IDS[game.PlaceId] then
    warn("[BF-Autofarm] Unsupported place " .. tostring(game.PlaceId) .. " — Blox Fruits seas only (2753915549/4442272183/7449423635)")
    return
end

local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local TweenService = game:GetService("TweenService")
local RunService = game:GetService("RunService")
local VirtualUser = game:GetService("VirtualUser")
local HttpService = game:GetService("HttpService")
local UserInputService = game:GetService("UserInputService")
local TeleportService = game:GetService("TeleportService")
local Workspace = workspace

local ENV = (type(getgenv) == "function" and getgenv()) or _G

-- ============================================================================
-- Constants (tuning / limits / paths)
-- ============================================================================
local CONFIG_FILE = "bloxfruits_autofarm_config.json" -- executor filesystem config
local PLACE_ID = game.PlaceId

-- Safe teleport: small tween hops instead of one giant CFrame jump (anti-kick).
local TP_STEP_MIN = 3            -- studs per hop (lower bound)
local TP_STEP_MAX = 5            -- studs per hop (upper bound)
local TP_TIME_MIN = 0.05         -- seconds per hop (lower bound)
local TP_TIME_MAX = 0.10         -- seconds per hop (upper bound)
local TP_JITTER_MIN = 0.8        -- duration multiplier (lower bound)
local TP_JITTER_MAX = 1.2        -- duration multiplier (upper bound)
local TP_MAX_HOPS = 2500         -- hard cap of hops per single teleport (~7.5k studs)
local TP_REACH = 0.85            -- studs; consider arrived below this distance
local TP_GROUND_WAIT = 1.5       -- seconds to wait for landing before moving
local TP_COMBAT_WAIT = 1.0       -- seconds to wait for a combat tag to expire
local TP_COOLDOWN = 0.45         -- seconds between farm teleports

-- Combat / farming
local ATTACK_RANGE = 14          -- studs; teleport closer only when target is farther
local ATTACK_OFFSET_MIN = 3      -- studs stand-off from enemy after teleport
local ATTACK_OFFSET_MAX = 5
local FARM_TICK = 0.05           -- yield of the main farm loop
local QUEST_POLL_INTERVAL = 2.0  -- how often the active quest is re-read from server
local QUEST_START_GRACE = 5.0    -- ignore "no quest" reply right after StartQuest
local QUEST_START_RETRY = 2.0    -- delay before retrying a failed StartQuest
local DEFAULT_QUEST_KILLS = 8    -- most Blox Fruits quests need 8 kills
local ENEMY_RESPAWN_WAIT = 4.0   -- seconds between hops to the island when no enemies
local ENEMY_SCAN_CAP = 700       -- instances visited in fallback enemy scan
local NPC_SCAN_CAP = 3000        -- instances visited when searching for a quest NPC
local ISLAND_SCAN_CAP = 3000     -- instances visited when searching for an island model
local ABILITY_COOLDOWNS = {      -- approximate cooldown per ability key (seconds)
    { key = "Z", cooldown = 2.2 },
    { key = "X", cooldown = 4.5 },
    { key = "C", cooldown = 7.0 },
    { key = "V", cooldown = 10.0 },
}

-- Drops / collectibles / selling
local COLLECT_INTERVAL = 3.0     -- seconds between collectible scans
local COLLECT_SCAN_CAP = 5000    -- max workspace instances visited per scan
local COLLECT_COOLDOWN = 20.0    -- ignore the same collectible for this long after attempt
local COLLECT_REACH = 3.5        -- studs from collectible before interacting
local SELL_INTERVAL = 25.0       -- seconds between auto-sell attempts

-- Anti-AFK / reconnect
local ANTI_AFK_INTERVAL = 55.0   -- seconds without input before simulated activity
local REJOIN_DELAY = 3.0         -- seconds before reconnect attempt
local REJOIN_RETRIES = 3
local REJOIN_RETRY_DELAY = 4.0

-- UI
local UI_NAME = "BFAutoFarm"
local FPS_UPDATE_INTERVAL = 0.25

-- ============================================================================
-- Config (persisted JSON via writefile/readfile when the executor provides them)
-- ============================================================================
local Config = {
    island = "Auto",         -- island name from QUESTS or "Auto" (pick by level)
    enemy = "Auto",          -- enemy name or "Auto" (use quest's target enemies)
    radius = 150,            -- collectible scan radius in studs (20-400)
    attackDelay = 0.25,      -- seconds between attack ticks (0.05-1.0)
    teleportDelay = 0.35,    -- pause after arriving before actions (0.1-2.0)
    autoQuest = true,        -- take/advance quests automatically
    autoCollect = true,      -- collect chests/fruits/drops in radius
    autoSell = false,        -- attempt fruit selling via remotes
    safeTeleport = true,     -- smooth stepped teleports instead of instant CFrame
    keybind = "K",           -- toggle farm on/off
    useFruit = false,        -- weapon mode: fruit
    useMelee = true,         -- weapon mode: melee / fighting style
    useGun = false,          -- weapon mode: gun
}

local function saveConfig()
    if type(writefile) ~= "function" then return false end
    local ok, encoded = pcall(function()
        return HttpService:JSONEncode(Config)
    end)
    if not ok or type(encoded) ~= "string" then
        warn("[BF-Autofarm] config encode failed: " .. tostring(encoded))
        return false
    end
    local ok2, err = pcall(writefile, CONFIG_FILE, encoded)
    if not ok2 then
        warn("[BF-Autofarm] config save failed: " .. tostring(err))
        return false
    end
    return true
end

local function sanitizeConfig()
    Config.radius = math.clamp(tonumber(Config.radius) or 150, 20, 400)
    Config.attackDelay = math.clamp(tonumber(Config.attackDelay) or 0.25, 0.05, 1.0)
    Config.teleportDelay = math.clamp(tonumber(Config.teleportDelay) or 0.35, 0.1, 2.0)
    if type(Config.island) ~= "string" or Config.island == "" then Config.island = "Auto" end
    if type(Config.enemy) ~= "string" or Config.enemy == "" then Config.enemy = "Auto" end
    if type(Config.keybind) ~= "string" or #Config.keybind == 0 then Config.keybind = "K" end
    Config.autoQuest = Config.autoQuest == true
    Config.autoCollect = Config.autoCollect == true
    Config.autoSell = Config.autoSell == true
    Config.safeTeleport = Config.safeTeleport == true
    Config.useFruit = Config.useFruit == true
    Config.useMelee = Config.useMelee == true
    Config.useGun = Config.useGun == true
    if not (Config.useFruit or Config.useMelee or Config.useGun) then Config.useMelee = true end
end

local function loadConfig()
    if type(readfile) ~= "function" then return false end
    local exists = true
    if type(isfile) == "function" then
        local okf, res = pcall(isfile, CONFIG_FILE)
        exists = okf and res == true
    end
    if not exists then return false end
    local ok, raw = pcall(readfile, CONFIG_FILE)
    if not ok or type(raw) ~= "string" or #raw == 0 then return false end
    local ok2, decoded = pcall(function()
        return HttpService:JSONDecode(raw)
    end)
    if not ok2 or type(decoded) ~= "table" then
        warn("[BF-Autofarm] config decode failed, using defaults")
        return false
    end
    for key, value in pairs(Config) do
        local loaded = decoded[key]
        if loaded ~= nil and type(loaded) == type(value) then
            Config[key] = loaded
        end
    end
    sanitizeConfig()
    return true
end

-- ============================================================================
-- State (module flags and per-session runtime data)
-- ============================================================================
local State = {
    running = false,
    stopping = false,
    currentTask = "Idle",
    target = nil,
    activeQuest = nil,          -- current quest table entry
    questKills = 0,             -- locally counted kills for the active quest
    killTargetExtra = 0,        -- raised if server says the quest is still active
    lastQuest = nil,            -- kept to restore if StartQuest says "already have quest"
    startedAt = 0,              -- os.clock() when current quest was started
    nextStartAttemptAt = 0,
    trackedAlive = {},          -- [enemy model] = true, for kill counting
    character = nil,
    humanoid = nil,
    root = nil,
    charConnections = {},
    farmConnections = {},
    persistentConnections = {},
    thread = nil,
    ui = nil,
    safeCFrame = nil,           -- where Stop returns the character
    lastInputTime = os.clock(),
    rejoining = false,
    collected = setmetatable({}, { __mode = "k" }),
    nextTeleportAt = 0,
    nextAttackAt = 0,
    nextCollectAt = 0,
    nextSellAt = 0,
    nextIslandHop = 0,
    lastRemoteQuestStatus = "unknown",
    lastWarnByKey = {},
    abilityLastUsed = {},       -- [key] = os.clock()
    attackWarnedNoTool = false,
    questFailures = {},         -- [questName] = rejected StartQuest count this session
    destroyed = false,
    uiRefresh = nil,            -- optional callback installed by UI
}

-- ============================================================================
-- Utils (distance, scanning, character/root helpers, safeTP)
-- ============================================================================
local Utils = {}

function Utils.randomFloat(minV, maxV)
    return minV + math.random() * (maxV - minV)
end

function Utils.jitter()
    return Utils.randomFloat(TP_JITTER_MIN, TP_JITTER_MAX)
end

function Utils.warnOnce(key, message)
    local now = os.clock()
    local last = State.lastWarnByKey[key] or 0
    if now - last < 10 then return end
    State.lastWarnByKey[key] = now
    warn("[BF-Autofarm] " .. message)
end

function Utils.dist2D(a, b)
    local dx, dz = a.X - b.X, a.Z - b.Z
    return math.sqrt(dx * dx + dz * dz)
end

function Utils.dist3D(a, b)
    local dx, dy, dz = a.X - b.X, a.Y - b.Y, a.Z - b.Z
    return math.sqrt(dx * dx + dy * dy + dz * dz)
end

function Utils.getCharacter()
    local lp = Players.LocalPlayer
    if not lp then return nil end
    local char = lp.Character
    if char and char.Parent then return char end
    return State.character
end

function Utils.getHumanoid()
    local char = Utils.getCharacter()
    if char then
        local hum = char:FindFirstChildOfClass("Humanoid")
        if hum then
            State.humanoid = hum
            return hum
        end
    end
    if State.humanoid and State.humanoid.Parent then return State.humanoid end
    return nil
end

function Utils.getRoot()
    local char = Utils.getCharacter()
    if char then
        local root = char:FindFirstChild("HumanoidRootPart")
        if root and root:IsA("BasePart") then
            State.root = root
            return root
        end
    end
    if State.root and State.root.Parent then return State.root end
    return nil
end

function Utils.isAlive()
    local hum = Utils.getHumanoid()
    return hum ~= nil and hum.Health > 0 and Utils.getRoot() ~= nil
end

function Utils.ensureCharacter()
    local lp = Players.LocalPlayer
    if not lp then return false end
    local char = lp.Character
    if not char or not char.Parent then return false end
    local hum = char:FindFirstChildOfClass("Humanoid")
    local root = char:FindFirstChild("HumanoidRootPart")
    if not hum or not root then return false end
    if State.character ~= char then
        State.character = char
        State.humanoid = hum
        State.root = root
        State.trackedAlive = {}
    else
        State.humanoid = hum
        State.root = root
    end
    return hum.Health > 0
end

function Utils.getEnemyRoot(model)
    if not model or not model.Parent then return nil end
    local root = model:FindFirstChild("HumanoidRootPart")
    if root and root:IsA("BasePart") then return root end
    local primary = model.PrimaryPart
    if primary and primary:IsA("BasePart") then return primary end
    local head = model:FindFirstChild("Head")
    if head and head:IsA("BasePart") then return head end
    local upper = model:FindFirstChild("UpperTorso")
    if upper and upper:IsA("BasePart") then return upper end
    return nil
end

function Utils.isEnemyAlive(model)
    if not model or not model.Parent then return false end
    if not model:IsA("Model") or not model:IsDescendantOf(Workspace) then return false end
    local hum = model:FindFirstChildOfClass("Humanoid")
    if not hum or hum.Health <= 0 then return false end
    return Utils.getEnemyRoot(model) ~= nil
end

function Utils.matchesAny(name, patterns)
    if not patterns or #patterns == 0 then return true end
    local lower = string.lower(tostring(name))
    for i = 1, #patterns do
        local pattern = string.lower(tostring(patterns[i]))
        if pattern ~= "" and string.find(lower, pattern, 1, true) then return true end
    end
    return false
end

-- Returns list of { model, root, humanoid, name }. Uses workspace.Enemies, falls back
-- to a bounded scan for Humanoid models. If patterns are given, filters by them;
-- with allowAnyIfNoMatch=true, a zero-match result returns all alive enemies instead.
function Utils.getEnemyList(patterns, allowAnyIfNoMatch)
    local results = {}
    local lp = Players.LocalPlayer
    local myChar = lp and lp.Character
    local folder = Workspace:FindFirstChild("Enemies")

    local function consider(model)
        if not model or model == myChar then return end
        if not model:IsA("Model") then return end
        if Players:GetPlayerFromCharacter(model) then return end
        if model:FindFirstAncestor("NPCs") then return end
        if not Utils.isEnemyAlive(model) then return end
        local root = Utils.getEnemyRoot(model)
        local hum = model:FindFirstChildOfClass("Humanoid")
        if not root or not hum then return end
        results[#results + 1] = { model = model, root = root, humanoid = hum, name = model.Name }
    end

    if folder then
        local children = folder:GetChildren()
        for i = 1, #children do consider(children[i]) end
    else
        local queue = { Workspace }
        local head = 1
        local visited = 0
        while head <= #queue and visited < ENEMY_SCAN_CAP do
            local inst = queue[head]
            head = head + 1
            visited = visited + 1
            if inst ~= Workspace then
                if inst:IsA("Model") and inst:FindFirstChildOfClass("Humanoid") then
                    consider(inst)
                end
            end
            if inst:IsA("Model") and inst:FindFirstChildOfClass("Humanoid") then
                -- don't descend into characters/enemies
            else
                local kids = inst:GetChildren()
                for i = 1, #kids do queue[#queue + 1] = kids[i] end
            end
        end
    end

    if not patterns or #patterns == 0 then return results end
    local matched = {}
    for i = 1, #results do
        if Utils.matchesAny(results[i].name, patterns) then
            matched[#matched + 1] = results[i]
        end
    end
    if #matched == 0 and allowAnyIfNoMatch then return results end
    return matched
end

function Utils.getClosestEnemy(patterns, origin, allowAnyIfNoMatch)
    local list = Utils.getEnemyList(patterns, allowAnyIfNoMatch)
    local best, bestDist = nil, math.huge
    for i = 1, #list do
        local entry = list[i]
        if entry.root and entry.root.Parent then
            local d = Utils.dist3D(origin, entry.root.Position)
            if d < bestDist then
                best, bestDist = entry, d
            end
        end
    end
    return best, bestDist, list
end

-- Bounded BFS. visitor(instance) may return true to skip descending into it.
function Utils.walk(root, maxVisited, visitor)
    local queue = { root }
    local head = 1
    local visited = 0
    while head <= #queue and visited < maxVisited do
        local inst = queue[head]
        head = head + 1
        visited = visited + 1
        local descend = true
        if inst ~= root then
            local ok, res = pcall(visitor, inst)
            if ok and res == true then descend = false end
        end
        if descend then
            local ok, kids = pcall(inst.GetChildren, inst)
            if ok and kids then
                for i = 1, #kids do queue[#queue + 1] = kids[i] end
            end
        end
    end
end

function Utils.isInAir(humanoid)
    if not humanoid then return false end
    local state = humanoid:GetState()
    if state == Enum.HumanoidStateType.Freefall or state == Enum.HumanoidStateType.Jumping then
        return true
    end
    local ok, mat = pcall(function() return humanoid.FloorMaterial end)
    if ok and mat == Enum.Material.Air then
        return state ~= Enum.HumanoidStateType.Seated and state ~= Enum.HumanoidStateType.Climbing
    end
    return false
end

function Utils.isInCombat()
    local lp = Players.LocalPlayer
    if not lp then return false end
    local okA, attrs = pcall(function() return lp:GetAttributes() end)
    if okA and type(attrs) == "table" then
        for k, v in pairs(attrs) do
            local lk = string.lower(tostring(k))
            if (string.find(lk, "combat", 1, true) or string.find(lk, "battle", 1, true)) and v == true then
                return true
            end
        end
    end
    local data = lp:FindFirstChild("Data")
    if data then
        local okB, dattrs = pcall(function() return data:GetAttributes() end)
        if okB and type(dattrs) == "table" then
            for k, v in pairs(dattrs) do
                local lk = string.lower(tostring(k))
                if (string.find(lk, "combat", 1, true) or string.find(lk, "battle", 1, true)) and v == true then
                    return true
                end
            end
        end
    end
    return false
end

-- Smooth stepped teleport. Returns true on arrival, false on abort/death.
-- opts.instant skips the walk; opts.ignoreStop allows movement while stopping;
-- opts.force keeps going even if State.running is false.
function Utils.safeTP(targetCFrame, opts)
    opts = opts or {}
    local root = Utils.getRoot()
    local hum = Utils.getHumanoid()
    if not root or not hum or hum.Health <= 0 then return false end
    if typeof(targetCFrame) ~= "CFrame" then return false end
    local targetPos = targetCFrame.Position

    if not Config.safeTeleport or opts.instant then
        local ok = pcall(function() root.CFrame = targetCFrame end)
        return ok
    end

    local ignoreStop = opts.ignoreStop == true

    local deadline = os.clock() + (opts.groundWait or TP_GROUND_WAIT)
    while Utils.isInAir(hum) and os.clock() < deadline do
        if not ignoreStop and not State.running then return false end
        task.wait(0.05)
        root = Utils.getRoot()
        hum = Utils.getHumanoid()
        if not root or not hum or hum.Health <= 0 then return false end
    end

    deadline = os.clock() + (opts.combatWait or TP_COMBAT_WAIT)
    while Utils.isInCombat() and os.clock() < deadline do
        if not ignoreStop and not State.running then return false end
        task.wait(0.05)
    end

    local rotation = targetCFrame - targetPos
    local hops = 0
    while hops < TP_MAX_HOPS do
        if not ignoreStop and not State.running and not opts.force then return false end
        root = Utils.getRoot()
        hum = Utils.getHumanoid()
        if not root or not hum or hum.Health <= 0 then return false end

        local cur = root.Position
        local delta = targetPos - cur
        local remaining = delta.Magnitude
        if remaining <= TP_REACH then
            pcall(function() root.CFrame = targetCFrame end)
            return true
        end

        local step = Utils.randomFloat(TP_STEP_MIN, TP_STEP_MAX)
        if step > remaining then step = remaining end
        local nextPos = cur + delta.Unit * step
        local goal
        if remaining - step <= TP_REACH then
            goal = CFrame.new(targetPos) * rotation
        else
            goal = CFrame.lookAt(nextPos, nextPos + delta.Unit)
        end

        local moveTime = Utils.randomFloat(TP_TIME_MIN, TP_TIME_MAX) * Utils.jitter()
        local okTween, tween = pcall(function()
            return TweenService:Create(root, TweenInfo.new(moveTime, Enum.EasingStyle.Linear), { CFrame = goal })
        end)
        if okTween and tween then
            tween:Play()
            task.wait(moveTime)
        else
            pcall(function() root.CFrame = goal end)
            task.wait(moveTime)
        end

        hops = hops + 1
        if hops % 7 == 0 then task.wait(Utils.randomFloat(0.01, 0.04)) end
    end
    return false
end

-- ============================================================================
-- Remotes (CommF_ RemoteFunction / CommE RemoteEvent discovery + safe calls)
-- ============================================================================
local Remotes = {
    commF = nil,
    commE = nil,
    folder = nil,
    initialized = false,
}

local function findDescendantBounded(root, maxVisited, predicate)
    local queue = { root }
    local head, visited = 1, 0
    while head <= #queue and visited < maxVisited do
        local inst = queue[head]
        head = head + 1
        visited = visited + 1
        if inst ~= root then
            local ok, res = pcall(predicate, inst)
            if ok and res then return inst end
        end
        local okK, kids = pcall(inst.GetChildren, inst)
        if okK and kids then
            for i = 1, #kids do queue[#queue + 1] = kids[i] end
        end
    end
    return nil
end

function Remotes.init()
    Remotes.folder = ReplicatedStorage:FindFirstChild("Remotes")
    if Remotes.folder then
        local f = Remotes.folder:FindFirstChild("CommF_")
        if f and f:IsA("RemoteFunction") then Remotes.commF = f end
        local e = Remotes.folder:FindFirstChild("CommE")
        if e and e:IsA("RemoteEvent") then Remotes.commE = e end
    end

    if not Remotes.commF then
        Remotes.commF = findDescendantBounded(ReplicatedStorage, 400, function(inst)
            if not inst:IsA("RemoteFunction") then return false end
            local n = string.lower(inst.Name)
            return n == "commf_" or n == "commf"
                or string.find(n, "commf", 1, true) ~= nil
                or string.find(n, "comm_f", 1, true) ~= nil
                or string.find(n, "command", 1, true) ~= nil
        end)
        if Remotes.commF then
            print("[BF-Autofarm] CommF_ not in Remotes; heuristic RemoteFunction: " .. Remotes.commF:GetFullName())
        end
    end

    if not Remotes.commE then
        Remotes.commE = findDescendantBounded(ReplicatedStorage, 400, function(inst)
            if not inst:IsA("RemoteEvent") then return false end
            local n = string.lower(inst.Name)
            return n == "comme"
                or string.find(n, "comme", 1, true) ~= nil
                or string.find(n, "comm_e", 1, true) ~= nil
                or string.find(n, "commevent", 1, true) ~= nil
        end)
        if Remotes.commE then
            print("[BF-Autofarm] CommE not in Remotes; heuristic RemoteEvent: " .. Remotes.commE:GetFullName())
        end
    end

    if Remotes.commF then
        print("[BF-Autofarm] CommF_ ready: " .. Remotes.commF:GetFullName())
    else
        warn("[BF-Autofarm] CommF_ RemoteFunction not found — remote commands disabled")
    end
    if Remotes.commE then
        print("[BF-Autofarm] CommE ready: " .. Remotes.commE:GetFullName())
    else
        warn("[BF-Autofarm] CommE RemoteEvent not found — event fallbacks disabled")
    end
    Remotes.initialized = true
end

function Remotes.invoke(action, ...)
    if not Remotes.commF or not Remotes.commF.Parent then Remotes.init() end
    if not Remotes.commF then return false, "no-remote" end
    local args = table.pack(...)
    local ok, result = pcall(function()
        return Remotes.commF:InvokeServer(action, table.unpack(args, 1, args.n))
    end)
    if not ok then
        Utils.warnOnce("invoke:" .. tostring(action), "InvokeServer('" .. tostring(action) .. "') failed: " .. tostring(result))
        return false, result
    end
    return true, result
end

function Remotes.fireCommE(eventName, ...)
    if not Remotes.commE or not Remotes.commE.Parent then Remotes.init() end
    if not Remotes.commE then return false end
    local args = table.pack(...)
    local ok, err = pcall(function()
        Remotes.commE:FireServer(eventName, table.unpack(args, 1, args.n))
    end)
    if not ok then
        Utils.warnOnce("fireE:" .. tostring(eventName), "CommE:FireServer failed: " .. tostring(err))
    end
    return ok
end

function Remotes.getLevel()
    local lp = Players.LocalPlayer
    if lp then
        local data = lp:FindFirstChild("Data")
        if data then
            local lvl = data:FindFirstChild("Level")
            if lvl then
                local n = tonumber(lvl.Value)
                if n then return n end
            end
        end
        local lvl2 = lp:FindFirstChild("Level")
        if lvl2 then
            local n = tonumber(lvl2.Value)
            if n then return n end
        end
    end
    local ok, res = Remotes.invoke("getPlayerLevel")
    if ok and tonumber(res) then return tonumber(res) end
    return 1
end

-- Parses the many shapes a quest reply can take into ("ok", name) / ("none", nil) / ("unknown", nil).
local function parseQuestName(value)
    if type(value) == "string" then
        local s = string.match(value, "^%s*(.-)%s*$") or ""
        local lower = string.lower(s)
        if s == "" or lower == "none" or lower == "nil" or lower == "false"
            or string.find(lower, "no quest", 1, true) ~= nil
            or string.find(lower, "don't have", 1, true) ~= nil
            or string.find(lower, "do not have", 1, true) ~= nil
            or string.find(lower, "not have a quest", 1, true) ~= nil
            or string.find(lower, "no active", 1, true) ~= nil then
            return "none", nil
        end
        if string.find(lower, "quest", 1, true) then
            local token = string.match(s, "[%w_]+Quest%d*")
            return "ok", token or s
        end
        return "unknown", nil
    elseif type(value) == "table" then
        local nameKeys = { "Quest", "quest", "QuestName", "questName", "Name", "name", "Id", "id", "CurrentQuest", "currentQuest" }
        for i = 1, #nameKeys do
            local v = value[nameKeys[i]]
            if type(v) == "string" then return parseQuestName(v) end
        end
        if value.Active == false or value.active == false or value.HasQuest == false then return "none", nil end
        if type(value.Active) == "string" and value.Active ~= "" then return parseQuestName(value.Active) end
        return "unknown", nil
    end
    return "unknown", nil
end

function Remotes.getActiveQuest()
    if not Remotes.commF or not Remotes.commF.Parent then Remotes.init() end
    if Remotes.commF then
        local actions = { "getQuest", "getActiveQuest", "getPlayerQuests" }
        for i = 1, #actions do
            local ok, result = pcall(function() return Remotes.commF:InvokeServer(actions[i]) end)
            if ok then
                local status, name = parseQuestName(result)
                if status ~= "unknown" then return status, name end
            end
        end
    end

    local lp = Players.LocalPlayer
    if lp then
        local okA, attrs = pcall(function() return lp:GetAttributes() end)
        if okA and type(attrs) == "table" then
            for k, v in pairs(attrs) do
                if string.find(string.lower(tostring(k)), "quest", 1, true) then
                    local st, nm = parseQuestName(v)
                    if st ~= "unknown" then return st, nm end
                end
            end
        end
        local containers = { lp, lp:FindFirstChild("Data") }
        for i = 1, #containers do
            local c = containers[i]
            if c then
                local kids = c:GetChildren()
                for j = 1, #kids do
                    local inst = kids[j]
                    if inst:IsA("ValueBase") and string.find(string.lower(inst.Name), "quest", 1, true) then
                        local st, nm = parseQuestName(inst.Value)
                        if st ~= "unknown" then return st, nm end
                    end
                end
                local okAt, at = pcall(function() return c:GetAttributes() end)
                if okAt and type(at) == "table" then
                    for k, v in pairs(at) do
                        if string.find(string.lower(tostring(k)), "quest", 1, true) then
                            local s2, n2 = parseQuestName(v)
                            if s2 ~= "unknown" then return s2, n2 end
                        end
                    end
                end
            end
        end
    end
    return "unknown", nil
end

local function looksLikeFailure(result)
    if type(result) == "string" then
        local lower = string.lower(result)
        local words = {
            "error", "not enough", "cannot", "can't", "can not", "already",
            "fail", "invalid", "not found", "too low", "denied", "require",
        }
        for i = 1, #words do
            if string.find(lower, words[i], 1, true) then return true, lower end
        end
    elseif result == false then
        return true, "false"
    end
    return false, ""
end

-- Returns started(boolean), rawResult, alreadyHaveQuest(boolean), serverRejected(boolean)
function Remotes.startQuest(entry)
    local ok, result = Remotes.invoke("StartQuest", entry.quest, entry.level)
    if not ok then return false, tostring(result), false, false end
    local failed, lower = looksLikeFailure(result)
    if failed then
        return false, tostring(result), string.find(lower, "already", 1, true) ~= nil, true
    end
    return true, result, false, false
end

function Remotes.abandonQuest()
    return Remotes.invoke("AbandonQuest")
end

-- ============================================================================
-- Quests (first-sea table; unknown active quests from second/third sea are
-- handled dynamically by name, so the farm still works when they are active)
-- ============================================================================
local QUESTS = {
    { quest = "BanditQuest1",   level = 1,   island = "Starter Island",  giver = "Bandit",    enemies = { "Bandit" },                          kills = 5 },
    { quest = "BanditQuest2",   level = 10,  island = "Bandit Village",  giver = "Bandit",    enemies = { "Bandit" },                          kills = 8 },
    { quest = "JungleQuest",    level = 15,  island = "Jungle",          giver = "Jungle",    enemies = { "Monkey", "Gorilla" },               kills = 8 },
    { quest = "PirateQuest",    level = 30,  island = "Pirate Village",  giver = "Pirate",    enemies = { "Pirate", "Brute" },                 kills = 8 },
    { quest = "DesertQuest",    level = 60,  island = "Desert",          giver = "Desert",    enemies = { "Desert Bandit", "Desert Officer" }, kills = 8 },
    { quest = "SnowQuest",      level = 90,  island = "Frozen Village",  giver = "Snow",      enemies = { "Snow Bandit", "Snowman" },          kills = 8 },
    { quest = "MarineQuest",    level = 120, island = "Marine Fortress", giver = "Marine",    enemies = { "Marine", "Marine Captain" },        kills = 8 },
    { quest = "SkyQuest",       level = 150, island = "Skylands",        giver = "Sky",       enemies = { "Fajita Warrior", "Fajita Rebel" },  kills = 8 },
    { quest = "ColosseumQuest", level = 180, island = "Colosseum",       giver = "Colosseum", enemies = { "Gladiator" },                       kills = 8 },
    { quest = "MagmaQuest",     level = 210, island = "Magma Village",   giver = "Magma",     enemies = { "Magma Ninja", "Lava Pirate" },      kills = 8 },
    { quest = "FishmanQuest",   level = 240, island = "Underwater City", giver = "Fishman",   enemies = { "Fishman Warrior", "Fishman" },      kills = 8 },
    { quest = "PrisonQuest",    level = 300, island = "Prison",          giver = "Prison",    enemies = { "Prisoner", "Dangerous Prisoner" },  kills = 8 },
    { quest = "MansionQuest",   level = 375, island = "Mansion",         giver = "Mansion",   enemies = { "Raider", "Mercenary" },             kills = 8 },
    { quest = "FountainQuest",  level = 450, island = "Fountain City",   giver = "Fountain",  enemies = { "Mercenary", "Raider", "Pirate" },   kills = 8 },
}

local Quests = { list = QUESTS }

local function positionFromModel(model)
    if not model then return nil end
    if model:IsA("BasePart") then return model.Position end
    local ok, pivot = pcall(function() return model:GetPivot() end)
    if ok and pivot then
        local p = pivot.Position
        if p and (p.X ~= 0 or p.Y ~= 0 or p.Z ~= 0) then return p end
    end
    local root = model:FindFirstChild("HumanoidRootPart") or model:FindFirstChild("Head") or model.PrimaryPart
    if root and root:IsA("BasePart") then return root.Position end
    return nil
end

function Quests.findByName(name)
    if type(name) ~= "string" then return nil end
    local lower = string.lower(string.match(name, "^%s*(.-)%s*$") or name)
    for i = 1, #QUESTS do
        if string.lower(QUESTS[i].quest) == lower then return QUESTS[i] end
    end
    return nil
end

function Quests.synthesize(name, level)
    local base = string.gsub(tostring(name), "Quest%d*$", "")
    if base == "" then base = tostring(name) end
    local giver = string.gsub(base, "[_%d]+$", "")
    return {
        quest = tostring(name),
        level = tonumber(level) or 1,
        island = base,
        giver = giver,
        enemies = {},
        kills = DEFAULT_QUEST_KILLS,
        dynamic = true,
    }
end

function Quests.islands()
    local seen, out = {}, { "Auto" }
    for i = 1, #QUESTS do
        local isl = QUESTS[i].island
        if isl and not seen[isl] then seen[isl] = true; out[#out + 1] = isl end
    end
    return out
end

function Quests.enemies()
    local seen, out = {}, { "Auto" }
    for i = 1, #QUESTS do
        local list = QUESTS[i].enemies or {}
        for j = 1, #list do
            if not seen[list[j]] then seen[list[j]] = true; out[#out + 1] = list[j] end
        end
    end
    return out
end

function Quests.selectForLevel(level)
    local islandFilter = Config.island ~= "Auto" and Config.island or nil
    local best, fallback
    for i = 1, #QUESTS do
        local q = QUESTS[i]
        if not q.disabled and (not islandFilter or q.island == islandFilter) then
            if not fallback or q.level < fallback.level then fallback = q end
            if q.level <= level and (not best or q.level >= best.level) then best = q end
        end
    end
    if islandFilter then
        if best or fallback then return best or fallback end
    elseif best or fallback then
        return best or fallback
    end
    -- Every entry was rejected by the server this session: fall back to the first entry.
    return QUESTS[1]
end

function Quests.enemyPatterns(entry)
    if Config.enemy ~= "Auto" then return { Config.enemy } end
    if entry and entry.enemies and #entry.enemies > 0 then return entry.enemies end
    if entry then
        local base = string.gsub(tostring(entry.quest), "Quest%d*$", "")
        if base ~= "" then return { base } end
    end
    return {}
end

function Quests.findNPCPosition(entry)
    if not entry then return nil end
    local giver = entry.giver
    if type(giver) ~= "string" or giver == "" then return nil end
    local target = string.lower(giver)
    local myChar = Players.LocalPlayer and Players.LocalPlayer.Character
    local enemiesFolder = Workspace:FindFirstChild("Enemies")

    local function isCandidate(inst)
        if not inst:IsA("Model") or inst == myChar then return false end
        if enemiesFolder and inst:IsDescendantOf(enemiesFolder) then return false end
        local n = string.lower(inst.Name)
        if n ~= target and not string.find(n, target, 1, true) then return false end
        local hum = inst:FindFirstChildOfClass("Humanoid")
        local root = inst:FindFirstChild("HumanoidRootPart") or inst:FindFirstChild("Head") or inst.PrimaryPart
        return hum ~= nil and root ~= nil
    end

    local npcFolder = Workspace:FindFirstChild("NPCs")
    if npcFolder then
        local exactPos, containsPos
        Utils.walk(npcFolder, 800, function(inst)
            if inst:IsA("Model") and inst ~= myChar then
                local n = string.lower(inst.Name)
                local exact = n == target
                if exact or string.find(n, target, 1, true) then
                    local root = inst:FindFirstChild("HumanoidRootPart") or inst:FindFirstChild("Head") or inst.PrimaryPart
                    if root and root:IsA("BasePart") then
                        if exact and not exactPos then exactPos = root.Position end
                        if not containsPos then containsPos = root.Position end
                    end
                end
            end
            return exactPos ~= nil
        end)
        if exactPos then return exactPos end
        if containsPos then return containsPos end
    end

    local exactPos, containsPos
    Utils.walk(Workspace, NPC_SCAN_CAP, function(inst)
        if enemiesFolder and (inst == enemiesFolder or inst:IsDescendantOf(enemiesFolder)) then return true end
        if inst == myChar then return true end
        if inst:IsA("Model") and isCandidate(inst) then
            local pos = positionFromModel(inst)
            if pos then
                if string.lower(inst.Name) == target then
                    if not exactPos then exactPos = pos end
                elseif not containsPos then
                    containsPos = pos
                end
            end
        end
        return exactPos ~= nil
    end)
    return exactPos or containsPos
end

function Quests.findIslandPosition(entry)
    if not entry then return nil end
    local candidates = {}
    local seen = {}
    local function add(value)
        if type(value) ~= "string" then return end
        local t = string.lower(value)
        if #t > 0 and not seen[t] then seen[t] = true; candidates[#candidates + 1] = t end
    end
    add(entry.island)
    add(entry.giver)
    if #candidates == 0 then return nil end

    local myChar = Players.LocalPlayer and Players.LocalPlayer.Character
    local enemiesFolder = Workspace:FindFirstChild("Enemies")
    local npcFolder = Workspace:FindFirstChild("NPCs")
    local best, bestScore = nil, 0
    Utils.walk(Workspace, ISLAND_SCAN_CAP, function(inst)
        if inst == myChar or inst == enemiesFolder or inst == npcFolder then return true end
        if inst:IsA("Model") then
            local n = string.lower(inst.Name)
            for i = 1, #candidates do
                local c = candidates[i]
                local score = 0
                if n == c then
                    score = 3
                elseif #c > 3 and string.find(n, c, 1, true) then
                    score = 2
                end
                if score > bestScore then
                    local pos = positionFromModel(inst)
                    if pos then best, bestScore = pos, score end
                end
            end
        end
        return bestScore >= 3
    end)
    return best
end

-- ============================================================================
-- Combat (weapon selection, attack simulation, ability keys)
-- ============================================================================
local Combat = {}

local MELEE_NAMES = {
    "Combat", "Black Leg", "Electro", "Fishman Karate", "Superhuman",
    "Death Step", "Sharkman Karate", "Dragon Talon", "Godhuman", "Sanguine Art",
}
local GUN_NAMES = {
    "Slingshot", "Flintlock", "Dual Flintlock", "Musket", "Cannon", "Bazooka",
    "Acidum Rifle", "Soul Guitar", "Serpent Bow", "Kabucha", "Skull Guitar",
}
local KEYCODES = {
    Z = Enum.KeyCode.Z,
    X = Enum.KeyCode.X,
    C = Enum.KeyCode.C,
    V = Enum.KeyCode.V,
}

local function nameInList(name, list)
    local lower = string.lower(tostring(name))
    for i = 1, #list do
        if string.lower(list[i]) == lower then return true end
    end
    return false
end

local function isFruitToolName(name)
    if string.find(string.lower(tostring(name)), "fruit", 1, true) then return true end
    if nameInList(name, MELEE_NAMES) or nameInList(name, GUN_NAMES) then return false end
    return string.match(tostring(name), "^[%a%d]+%-[%a%d%-]+$") ~= nil
end

function Combat.mode()
    if Config.useFruit then return "Fruit" end
    if Config.useMelee then return "Melee" end
    if Config.useGun then return "Gun" end
    return "Melee"
end

function Combat.toolMatches(tool, mode)
    if not tool or not tool:IsA("Tool") then return false end
    local name = tool.Name
    if mode == "Fruit" then return isFruitToolName(name) end
    if mode == "Melee" then return nameInList(name, MELEE_NAMES) end
    if mode == "Gun" then return nameInList(name, GUN_NAMES) end
    return false
end

local function getOwnedTools()
    local tools = {}
    local char = State.character or Utils.getCharacter()
    local lp = Players.LocalPlayer
    local packs = { char, lp and lp:FindFirstChild("Backpack") }
    for p = 1, #packs do
        local pack = packs[p]
        if pack then
            local kids = pack:GetChildren()
            for i = 1, #kids do
                if kids[i]:IsA("Tool") then tools[#tools + 1] = kids[i] end
            end
        end
    end
    return tools
end

function Combat.ensureWeapon()
    local hum = Utils.getHumanoid()
    local char = Utils.getCharacter()
    if not hum or not char or hum.Health <= 0 then return nil end
    local mode = Combat.mode()
    local tools = getOwnedTools()
    local desired = nil
    for i = 1, #tools do
        if Combat.toolMatches(tools[i], mode) then
            desired = tools[i]
            break
        end
    end
    local equipped = char:FindFirstChildOfClass("Tool")
    if not desired then return equipped end
    if equipped ~= desired then
        local ok = pcall(function() hum:EquipTool(desired) end)
        if not ok then
            Utils.warnOnce("equiptool", "EquipTool failed for " .. tostring(desired.Name))
        end
        task.wait(0.05)
    end
    return desired
end

function Combat.sendKey(keyCode)
    pcall(function() VirtualUser:CaptureController() end)
    local pressed = pcall(function() VirtualUser:SendKeyEvent(keyCode, true) end)
    task.wait(0.03)
    pcall(function() VirtualUser:SendKeyEvent(keyCode, false) end)
    if not pressed then
        -- some executors/VirtualUser builds want the raw VirtualKeyCode number
        local okV, vk = pcall(function() return keyCode.Value end)
        if okV and vk then
            pcall(function() VirtualUser:SendKeyEvent(vk, true) end)
            task.wait(0.03)
            pcall(function() VirtualUser:SendKeyEvent(vk, false) end)
        end
    end
end

function Combat.updateAbilities(now)
    local mode = Combat.mode()
    for i = 1, #ABILITY_COOLDOWNS do
        local info = ABILITY_COOLDOWNS[i]
        local last = State.abilityLastUsed[info.key] or 0
        local cooldown = info.cooldown
        if mode == "Gun" then cooldown = cooldown * 1.5 end
        if now - last >= cooldown * Utils.jitter() then
            local keyCode = KEYCODES[info.key]
            if keyCode then
                State.abilityLastUsed[info.key] = now
                Combat.sendKey(keyCode)
            end
        end
    end
end

local function aimAt(root, targetPos)
    local pos = root.Position
    local flat = Vector3.new(targetPos.X, pos.Y, targetPos.Z)
    if (flat - pos).Magnitude > 0.1 then
        pcall(function() root.CFrame = CFrame.lookAt(pos, flat) end)
    end
    local cam = Workspace.CurrentCamera
    if cam then
        pcall(function()
            cam.CFrame = CFrame.lookAt(cam.CFrame.Position, targetPos + Vector3.new(0, 1, 0))
        end)
    end
end

function Combat.attack(targetEntry, now)
    local root = Utils.getRoot()
    local hum = Utils.getHumanoid()
    if not root or not hum or hum.Health <= 0 then return end
    if not targetEntry or not targetEntry.root or not targetEntry.root.Parent then return end
    aimAt(root, targetEntry.root.Position)

    local tool = Combat.ensureWeapon()
    if tool then
        pcall(function() tool:Activate() end)
    elseif not State.attackWarnedNoTool then
        State.attackWarnedNoTool = true
        Utils.warnOnce("notool", "No matching tool in character/backpack — using clicks only")
    end

    pcall(function() VirtualUser:CaptureController() end)
    local clickPos = Vector2.new(0, 0)
    local cam = Workspace.CurrentCamera
    if cam then
        local vs = cam.ViewportSize
        clickPos = Vector2.new(vs.X * 0.5, vs.Y * 0.5)
    end
    pcall(function() VirtualUser:ClickButton1(clickPos) end)
    pcall(function()
        VirtualUser:Button1Down(clickPos)
        VirtualUser:Button1Up(clickPos)
    end)

    Combat.updateAbilities(now)
end

-- ============================================================================
-- Collect (chests / fruit spawns / drops within Config.radius + auto-sell)
-- ============================================================================
local Collect = {}

local COLLECT_KEYWORDS = { "chest", "fruit", "drop" }
local FRUIT_NAME_PATTERN = "^[%a%d]+%-[%a%d%-]+$"

local function isCollectible(inst)
    local name = inst.Name
    local lower = string.lower(name)
    for i = 1, #COLLECT_KEYWORDS do
        if string.find(lower, COLLECT_KEYWORDS[i], 1, true) then return true end
    end
    if inst:IsA("Tool") or inst:IsA("Model") then
        if string.match(name, FRUIT_NAME_PATTERN) then return true end
    end
    return false
end

local function getCollectiblePosition(inst)
    if inst:IsA("BasePart") then return inst.Position end
    if inst:IsA("Tool") then
        local handle = inst:FindFirstChild("Handle")
        if handle and handle:IsA("BasePart") then return handle.Position end
    end
    if inst:IsA("Model") then
        local ok, pivot = pcall(function() return inst:GetPivot() end)
        if ok and pivot then
            local p = pivot.Position
            if p and (p.X ~= 0 or p.Y ~= 0 or p.Z ~= 0) then return p end
        end
        local part = inst.PrimaryPart or inst:FindFirstChildWhichIsA("BasePart")
        if part then return part.Position end
    end
    return nil
end

function Collect.findNearest()
    local root = Utils.getRoot()
    if not root then return nil end
    local origin = root.Position
    local radius = Config.radius
    local now = os.clock()
    local myChar = Utils.getCharacter()
    local candidates = {}

    Utils.walk(Workspace, COLLECT_SCAN_CAP, function(inst)
        if inst == myChar then return true end
        if inst:IsA("Model") and inst:FindFirstChildOfClass("Humanoid") then return true end
        if not (inst:IsA("Model") or inst:IsA("BasePart") or inst:IsA("Tool")) then return false end
        if not isCollectible(inst) then return inst:IsA("BasePart") end
        local pos = getCollectiblePosition(inst)
        if pos then
            local d = Utils.dist3D(origin, pos)
            if d <= radius then
                local lastTry = State.collected[inst]
                if not lastTry or now - lastTry >= COLLECT_COOLDOWN then
                    candidates[#candidates + 1] = { model = inst, pos = pos, dist = d }
                end
            end
        end
        return true -- matched entity: skip its children to avoid duplicate matches
    end)

    local best = nil
    for i = 1, #candidates do
        if not best or candidates[i].dist < best.dist then best = candidates[i] end
    end
    return best
end

local function findPrompt(rootInst)
    if rootInst:IsA("ProximityPrompt") then return rootInst end
    local queue = { rootInst }
    local head, visited = 1, 0
    while head <= #queue and visited < 40 do
        local inst = queue[head]
        head = head + 1
        visited = visited + 1
        if inst:IsA("ProximityPrompt") then return inst end
        local ok, kids = pcall(inst.GetChildren, inst)
        if ok and kids then
            for i = 1, #kids do queue[#queue + 1] = kids[i] end
        end
    end
    return nil
end

function Collect.interact(candidate)
    local root = Utils.getRoot()
    if not root then return false end
    local targetPos = candidate.pos
    local offset = Vector3.new(Utils.randomFloat(-1.5, 1.5), 0, Utils.randomFloat(-1.5, 1.5))
    State.currentTask = "Collecting: " .. tostring(candidate.model.Name)
    local arrived = Utils.safeTP(CFrame.new(targetPos + offset))
    if not arrived then return false end
    task.wait(math.clamp(Config.teleportDelay * 0.5, 0.05, 0.5))
    if not candidate.model or not candidate.model.Parent then return true end

    local prompt = findPrompt(candidate.model)
    if prompt and prompt.Enabled then
        local hold = tonumber(prompt.HoldDuration) or 0.1
        local okBegin = pcall(function() prompt:InputHoldBegin() end)
        task.wait(math.max(hold, 0.1) + 0.1)
        pcall(function() prompt:InputHoldEnd() end)
        if okBegin then
            task.wait(0.15)
            return true
        end
    end

    -- No usable prompt: touch the collectible directly.
    root = Utils.getRoot()
    if root then
        pcall(function() root.CFrame = CFrame.new(targetPos + Vector3.new(0, 0.5, 0)) end)
        task.wait(0.25)
    end
    return true
end

function Collect.tick()
    if not Config.autoCollect then return end
    if not Utils.ensureCharacter() then return end
    local candidate = Collect.findNearest()
    if not candidate then return end
    State.collected[candidate.model] = os.clock()
    local ok, err = pcall(Collect.interact, candidate)
    if not ok then
        Utils.warnOnce("collect", "Collect failed: " .. tostring(err))
    end
    task.wait(Config.teleportDelay * Utils.jitter())
end

function Collect.sell()
    if not Config.autoSell then return false end
    local actions = { "SellFruit", "SellAllFruits", "SellFruits" }
    for i = 1, #actions do
        local ok, res = Remotes.invoke(actions[i])
        if ok and res ~= nil and res ~= false then
            State.currentTask = "AutoSell: " .. actions[i] .. " -> " .. tostring(res)
            return true
        end
    end
    local usedEvent = false
    for i = 1, #actions do
        if Remotes.fireCommE(actions[i]) then usedEvent = true end
    end
    if usedEvent then
        State.currentTask = "AutoSell: attempted via CommE"
        return true
    end
    State.currentTask = "AutoSell: sell remote unavailable"
    return false
end

-- ============================================================================
-- Farm (quest state machine + single yielding farm loop)
-- ============================================================================
local Farm = {}

function Farm.setTask(text)
    State.currentTask = tostring(text)
end

function Farm.killTarget(entry)
    local base = (entry and tonumber(entry.kills)) or DEFAULT_QUEST_KILLS
    return base + (State.killTargetExtra or 0)
end

function Farm.setActive(entry)
    State.activeQuest = entry
    State.questKills = 0
    State.killTargetExtra = 0
    State.trackedAlive = {}
    State.startedAt = os.clock()
    State.lastQuest = nil
end

function Farm.applyRemoteQuest(status, activeName, level)
    State.lastRemoteQuestStatus = status
    if status == "unknown" then return end

    if status == "ok" and type(activeName) == "string" and activeName ~= "" then
        local entry = Quests.findByName(activeName)
        if not entry then
            entry = Quests.synthesize(activeName, level)
            Utils.warnOnce("unknownquest:" .. activeName, "Unknown quest '" .. activeName .. "' — generic enemy fallback")
        end
        if not State.activeQuest or State.activeQuest.quest ~= entry.quest then
            Farm.setActive(entry)
            Farm.setTask("Active quest: " .. entry.quest)
        elseif State.activeQuest.dynamic and entry.dynamic then
            State.activeQuest = entry
        end
    else
        -- "none" or empty name => server says there is no active quest
        if State.activeQuest then
            if os.clock() - State.startedAt < QUEST_START_GRACE then return end
            local old = State.activeQuest
            State.lastQuest = old
            State.activeQuest = nil
            State.questKills = 0
            State.killTargetExtra = 0
            State.trackedAlive = {}
            Farm.setTask("Quest complete: " .. old.quest .. " — returning to NPC")
        end
    end
end

function Farm.gotoNPC(entry)
    local pos = Quests.findNPCPosition(entry)
    if not pos then
        Utils.warnOnce("npc:" .. tostring(entry.giver), "Quest NPC not found for " .. tostring(entry.quest) .. " (" .. tostring(entry.giver) .. ") — calling StartQuest remotely")
        return false
    end
    local root = Utils.getRoot()
    if not root then return false end
    local dest = pos + Vector3.new(3, 0, 3)
    if Utils.dist3D(root.Position, dest) <= 6 then return true end
    Farm.setTask("Going to NPC: " .. tostring(entry.giver))
    local arrived = Utils.safeTP(CFrame.new(dest))
    if arrived and State.running then
        task.wait(Config.teleportDelay * Utils.jitter())
    end
    return arrived
end

function Farm.gotoIsland(entry)
    local pos = Quests.findIslandPosition(entry)
    if not pos then return false end
    local root = Utils.getRoot()
    if not root then return false end
    local dest = pos + Vector3.new(0, 5, 0)
    if Utils.dist3D(root.Position, dest) <= 30 then return false end
    Farm.setTask("Moving to island: " .. tostring(entry.island or entry.quest))
    local arrived = Utils.safeTP(CFrame.new(dest))
    if arrived and State.running then
        task.wait(Config.teleportDelay * Utils.jitter())
    end
    return arrived
end

function Farm.updateKillTracking(enemyList, countKills)
    local aliveNow = {}
    for i = 1, #enemyList do aliveNow[enemyList[i].model] = true end
    for model in pairs(State.trackedAlive) do
        if not Utils.isEnemyAlive(model) then
            State.trackedAlive[model] = nil
            if countKills then State.questKills = State.questKills + 1 end
        end
    end
    for model in pairs(aliveNow) do
        if Utils.isEnemyAlive(model) then State.trackedAlive[model] = true end
    end
end

function Farm.stepFarm(entry, countKills)
    local root = Utils.getRoot()
    local hum = Utils.getHumanoid()
    if not root or not hum or hum.Health <= 0 then return end
    local now = os.clock()
    local patterns = Quests.enemyPatterns(entry)
    local enemies = Utils.getEnemyList(patterns, true)
    Farm.updateKillTracking(enemies, countKills)

    if #enemies == 0 then
        if now >= State.nextIslandHop then
            State.nextIslandHop = now + ENEMY_RESPAWN_WAIT
            Farm.setTask("No enemies for " .. tostring(entry.quest) .. " — checking island")
            local moved = Farm.gotoIsland(entry)
            if not moved then
                Farm.setTask("Waiting for enemies: " .. tostring(entry.quest))
            end
        else
            Farm.setTask("Waiting for enemies: " .. tostring(entry.quest))
        end
        return
    end

    local origin = root.Position
    local target, bestDist = nil, math.huge
    for i = 1, #enemies do
        local e = enemies[i]
        if e.root and e.root.Parent then
            local d = Utils.dist3D(origin, e.root.Position)
            if d < bestDist then target, bestDist = e, d end
        end
    end
    if not target then return end
    State.target = target.model

    if countKills then
        Farm.setTask(string.format("Farming %s — %d/%d kills", tostring(entry.quest), State.questKills, Farm.killTarget(entry)))
    else
        Farm.setTask("AutoQuest off — farming " .. tostring(entry.quest))
    end

    if bestDist > ATTACK_RANGE then
        if now >= State.nextTeleportAt then
            local pos = target.root.Position
            local angle = math.random() * math.pi * 2
            local offs = Utils.randomFloat(ATTACK_OFFSET_MIN, ATTACK_OFFSET_MAX)
            local dest = pos + Vector3.new(math.cos(angle) * offs, 0, math.sin(angle) * offs)
            State.nextTeleportAt = now + TP_COOLDOWN
            local arrived = Utils.safeTP(CFrame.new(dest))
            if arrived and State.running then
                task.wait(Config.teleportDelay * Utils.jitter())
            end
        end
        return
    end

    if now >= State.nextAttackAt then
        State.nextAttackAt = now + math.clamp(Config.attackDelay, 0.05, 1.0) * Utils.jitter()
        local ok, err = pcall(Combat.attack, target, now)
        if not ok then Utils.warnOnce("attack", "Attack error: " .. tostring(err)) end
    end
end

function Farm.startNextQuest(level)
    local chosen = Quests.selectForLevel(level)
    if not chosen then
        Farm.setTask("No quest available for level " .. tostring(level))
        return
    end

    if not Config.autoQuest then
        Farm.stepFarm(chosen, false)
        return
    end

    local now = os.clock()
    if now < State.nextStartAttemptAt then
        Farm.setTask("Waiting to retry quest: " .. tostring(chosen.quest))
        return
    end

    Farm.gotoNPC(chosen)
    if not State.running then return end

    Farm.setTask("Taking quest: " .. tostring(chosen.quest))
    local started, result, already, rejected = Remotes.startQuest(chosen)
    if started then
        State.questFailures[chosen.quest] = nil
        Farm.setActive(chosen)
        State.nextStartAttemptAt = 0
        Farm.setTask("Quest started: " .. tostring(chosen.quest))
        return
    end

    if already then
        if State.lastQuest then
            local prev = State.lastQuest
            State.lastQuest = nil
            State.killTargetExtra = (State.killTargetExtra or 0) + 4
            State.activeQuest = prev
            State.questKills = 0
            State.trackedAlive = {}
            State.startedAt = os.clock()
            State.nextStartAttemptAt = 0
            Farm.setTask("Quest still active: " .. tostring(prev.quest) .. " — continuing")
            return
        end
        State.nextStartAttemptAt = os.clock() + QUEST_START_RETRY
        Farm.setTask("Quest already active — waiting for sync")
        return
    end

    if rejected then
        local fails = (State.questFailures[chosen.quest] or 0) + 1
        State.questFailures[chosen.quest] = fails
        if fails >= 3 then
            chosen.disabled = true
            State.questFailures[chosen.quest] = nil
            State.nextStartAttemptAt = 0
            Farm.setTask("Quest unavailable: " .. tostring(chosen.quest) .. " — picking another")
            return
        end
    end

    State.nextStartAttemptAt = os.clock() + QUEST_START_RETRY
    Farm.setTask("StartQuest failed: " .. tostring(result))
    task.wait(0.2)
end

function Farm.loop()
    State.nextStartAttemptAt = 0
    local nextPoll = 0
    while State.running do
        if not Utils.ensureCharacter() then
            Farm.setTask("Waiting for character/respawn")
            task.wait(0.3)
        else
            local now = os.clock()
            local level = Remotes.getLevel()

            if now >= nextPoll then
                nextPoll = now + QUEST_POLL_INTERVAL
                local okQ, status, activeName = pcall(Remotes.getActiveQuest)
                if okQ then
                    Farm.applyRemoteQuest(status, activeName, level)
                else
                    Utils.warnOnce("poll", "Quest poll error: " .. tostring(status))
                end
            end

            if Config.autoCollect and now >= State.nextCollectAt then
                State.nextCollectAt = now + COLLECT_INTERVAL
                local okC, errC = pcall(Collect.tick)
                if not okC then Utils.warnOnce("collect", "Collect error: " .. tostring(errC)) end
            end

            if Config.autoSell and now >= State.nextSellAt then
                State.nextSellAt = now + SELL_INTERVAL
                local okS, errS = pcall(Collect.sell)
                if not okS then Utils.warnOnce("sell", "Sell error: " .. tostring(errS)) end
            end

            if not State.running then break end

            if State.activeQuest then
                local entry = State.activeQuest
                local okF, errF = pcall(Farm.stepFarm, entry, true)
                if not okF then Utils.warnOnce("stepfarm", "Farm step error: " .. tostring(errF)) end

                -- Local completion check is used ONLY when the server quest state is unreadable.
                if State.lastRemoteQuestStatus == "unknown" and State.questKills >= Farm.killTarget(entry) then
                    State.lastQuest = entry
                    State.activeQuest = nil
                    State.questKills = 0
                    State.trackedAlive = {}
                    Farm.setTask("Quest likely complete: " .. tostring(entry.quest) .. " — returning to NPC")
                end
            else
                local okN, errN = pcall(Farm.startNextQuest, level)
                if not okN then Utils.warnOnce("startquest", "Quest start error: " .. tostring(errN)) end
            end
        end
        task.wait(FARM_TICK)
    end
    Farm.setTask("Stopped")
end

function Farm.start()
    if State.running then return end
    if State.stopping then
        Farm.setTask("Still stopping — wait a moment")
        return
    end
    if State.rejoining then
        Farm.setTask("Reconnecting — wait")
        return
    end
    Utils.ensureCharacter()
    local root = Utils.getRoot()
    if root and not State.safeCFrame then State.safeCFrame = root.CFrame end
    State.running = true
    State.stopping = false
    State.trackedAlive = {}
    State.abilityLastUsed = {}
    State.nextAttackAt = 0
    State.nextTeleportAt = 0
    State.nextCollectAt = 0
    State.nextSellAt = 0
    State.nextIslandHop = 0
    State.nextStartAttemptAt = 0
    Farm.setTask("Started")
    if State.uiRefresh then pcall(State.uiRefresh) end
    State.thread = task.spawn(function()
        local ok, err = pcall(Farm.loop)
        if not ok then
            warn("[BF-Autofarm] farm loop crashed: " .. tostring(err))
            State.currentTask = "Error: " .. tostring(err)
        end
        State.running = false
        State.thread = nil
        if State.uiRefresh then pcall(State.uiRefresh) end
    end)
end

function Farm.stop(opts)
    opts = opts or {}
    if State.stopping then return end
    if not State.running and not State.thread then
        Farm.setTask("Idle")
        if State.uiRefresh then pcall(State.uiRefresh) end
        return
    end
    State.stopping = true
    State.running = false
    Farm.setTask("Stopping...")
    if State.uiRefresh then pcall(State.uiRefresh) end
    for i = #State.farmConnections, 1, -1 do
        pcall(function() State.farmConnections[i]:Disconnect() end)
        State.farmConnections[i] = nil
    end

    task.spawn(function()
        local waited = 0
        while State.thread and waited < 0.6 do
            task.wait(0.05)
            waited = waited + 0.05
        end

        if not opts.skipReturn then
            local root = Utils.getRoot()
            local hum = Utils.getHumanoid()
            if root and hum and hum.Health > 0 then
                local dest = State.safeCFrame
                if not dest then
                    local spawn = Workspace:FindFirstChildOfClass("SpawnLocation")
                    if spawn then dest = spawn.CFrame + Vector3.new(0, 4, 0) end
                end
                if dest then
                    Farm.setTask("Returning to safe spot...")
                    pcall(function()
                        Utils.safeTP(dest, { ignoreStop = true, force = true, groundWait = 0.4, combatWait = 0.2 })
                    end)
                end
            end
        end

        State.target = nil
        State.stopping = false
        if State.destroyed then return end
        if State.running then
            Farm.setTask("Active")
        else
            Farm.setTask("Idle")
        end
        if State.uiRefresh then pcall(State.uiRefresh) end
    end)
end

-- ============================================================================
-- Teardown (declared before UI; full implementation follows the UI section)
-- ============================================================================
local Teardown = {}

-- ============================================================================
-- UI (dark compact ScreenGui: toggles, sliders, selectors, Start/Stop, status)
-- ============================================================================
local UI = { refreshers = {}, connections = {} }

local COLORS = {
    bg = Color3.fromRGB(17, 18, 22),
    header = Color3.fromRGB(24, 26, 32),
    row = Color3.fromRGB(27, 29, 36),
    text = Color3.fromRGB(232, 234, 240),
    muted = Color3.fromRGB(150, 155, 168),
    accent = Color3.fromRGB(72, 170, 255),
    on = Color3.fromRGB(58, 170, 96),
    off = Color3.fromRGB(58, 60, 70),
    danger = Color3.fromRGB(200, 64, 64),
    track = Color3.fromRGB(45, 48, 58),
}

local function nextOrder()
    UI._order = (UI._order or 0) + 1
    return UI._order
end

local function new(class, props, parent)
    local inst = Instance.new(class)
    for k, v in pairs(props or {}) do inst[k] = v end
    if parent then inst.Parent = parent end
    return inst
end

local function makeRow(parent, height)
    local row = new("Frame", {
        Size = UDim2.new(1, -20, 0, height or 28),
        BackgroundColor3 = COLORS.row,
        BorderSizePixel = 0,
        LayoutOrder = nextOrder(),
    }, parent)
    new("UICorner", { CornerRadius = UDim.new(0, 5) }, row)
    return row
end

local function rowLabel(row, text, width, xOffset)
    return new("TextLabel", {
        BackgroundTransparency = 1,
        Position = UDim2.fromOffset(xOffset or 10, 0),
        Size = UDim2.new(0, width or 110, 1, 0),
        Text = text,
        Font = Enum.Font.Gotham,
        TextSize = 13,
        TextColor3 = COLORS.text,
        TextXAlignment = Enum.TextXAlignment.Left,
    }, row)
end

local function makeToggle(parent, label, key, onChange)
    local row = makeRow(parent, 28)
    rowLabel(row, label, 170)
    local btn = new("TextButton", {
        AnchorPoint = Vector2.new(1, 0.5),
        Position = UDim2.new(1, -8, 0.5, 0),
        Size = UDim2.fromOffset(46, 20),
        BackgroundColor3 = Config[key] and COLORS.on or COLORS.off,
        BorderSizePixel = 0,
        Text = Config[key] and "ON" or "OFF",
        Font = Enum.Font.GothamBold,
        TextSize = 11,
        TextColor3 = COLORS.text,
        AutoButtonColor = false,
    }, row)
    new("UICorner", { CornerRadius = UDim.new(0, 10) }, btn)
    local function refresh()
        btn.Text = Config[key] and "ON" or "OFF"
        btn.BackgroundColor3 = Config[key] and COLORS.on or COLORS.off
    end
    UI.connections[#UI.connections + 1] = btn.MouseButton1Click:Connect(function()
        Config[key] = not Config[key]
        refresh()
        saveConfig()
        if onChange then pcall(onChange) end
    end)
    UI.refreshers[#UI.refreshers + 1] = refresh
    return refresh
end

local function makeSlider(parent, label, key, minV, maxV, step, fmt)
    local row = makeRow(parent, 30)
    rowLabel(row, label, 106)
    local valueLabel = new("TextLabel", {
        BackgroundTransparency = 1,
        Position = UDim2.new(1, -50, 0, 0),
        Size = UDim2.new(0, 42, 1, 0),
        Text = fmt(Config[key]),
        Font = Enum.Font.GothamBold,
        TextSize = 11,
        TextColor3 = COLORS.text,
        TextXAlignment = Enum.TextXAlignment.Right,
    }, row)
    local track = new("Frame", {
        Position = UDim2.new(1, -148, 0.5, 0),
        AnchorPoint = Vector2.new(0, 0.5),
        Size = UDim2.fromOffset(90, 6),
        BackgroundColor3 = COLORS.track,
        BorderSizePixel = 0,
    }, row)
    new("UICorner", { CornerRadius = UDim.new(0, 3) }, track)
    local fill = new("Frame", {
        Size = UDim2.new(0, 0, 1, 0),
        BackgroundColor3 = COLORS.accent,
        BorderSizePixel = 0,
    }, track)
    new("UICorner", { CornerRadius = UDim.new(0, 3) }, fill)
    local knob = new("Frame", {
        AnchorPoint = Vector2.new(0.5, 0.5),
        Position = UDim2.new(0, 0, 0.5, 0),
        Size = UDim2.fromOffset(12, 12),
        BackgroundColor3 = COLORS.text,
        BorderSizePixel = 0,
        ZIndex = 2,
    }, track)
    new("UICorner", { CornerRadius = UDim.new(1, 0) }, knob)

    local function apply(value)
        local alpha = math.clamp(((tonumber(value) or minV) - minV) / (maxV - minV), 0, 1)
        fill.Size = UDim2.new(alpha, 0, 1, 0)
        knob.Position = UDim2.new(alpha, 0, 0.5, 0)
        valueLabel.Text = fmt(Config[key])
    end
    local function setFromAlpha(alpha)
        alpha = math.clamp(alpha, 0, 1)
        local raw = minV + alpha * (maxV - minV)
        local snapped = math.floor((raw - minV) / step + 0.5) * step + minV
        snapped = math.clamp(snapped, minV, maxV)
        Config[key] = tonumber(string.format("%.2f", snapped)) or snapped
        apply(Config[key])
    end

    local dragging = false
    local function fromInput(input)
        local rel = (input.Position.X - track.AbsolutePosition.X) / math.max(track.AbsoluteSize.X, 1)
        setFromAlpha(rel)
    end
    local function beginDrag(input)
        if input.UserInputType == Enum.UserInputType.MouseButton1 or input.UserInputType == Enum.UserInputType.Touch then
            dragging = true
            fromInput(input)
        end
    end
    -- InputBegan fires on the topmost element under the pointer, so the filled
    -- part and the knob need their own handlers; persistence waits for InputEnded.
    UI.connections[#UI.connections + 1] = track.InputBegan:Connect(beginDrag)
    UI.connections[#UI.connections + 1] = fill.InputBegan:Connect(beginDrag)
    UI.connections[#UI.connections + 1] = knob.InputBegan:Connect(beginDrag)
    UI.connections[#UI.connections + 1] = UserInputService.InputChanged:Connect(function(input)
        if dragging and (input.UserInputType == Enum.UserInputType.MouseMovement or input.UserInputType == Enum.UserInputType.Touch) then
            fromInput(input)
        end
    end)
    UI.connections[#UI.connections + 1] = UserInputService.InputEnded:Connect(function(input)
        if dragging and (input.UserInputType == Enum.UserInputType.MouseButton1 or input.UserInputType == Enum.UserInputType.Touch) then
            dragging = false
            saveConfig()
        end
    end)

    apply(Config[key])
    UI.refreshers[#UI.refreshers + 1] = function() apply(Config[key]) end
end

local function makeSelector(parent, label, key, options)
    local row = makeRow(parent, 28)
    rowLabel(row, label, 90)
    local idx = 1
    local valueLabel = new("TextLabel", {
        BackgroundTransparency = 1,
        Position = UDim2.fromOffset(104, 0),
        Size = UDim2.new(1, -184, 1, 0),
        Text = tostring(Config[key]),
        Font = Enum.Font.GothamBold,
        TextSize = 11,
        TextColor3 = COLORS.text,
        TextXAlignment = Enum.TextXAlignment.Center,
        TextTruncate = Enum.TextTruncate.AtEnd,
    }, row)
    local function arrow(text, xOffset)
        local b = new("TextButton", {
            AnchorPoint = Vector2.new(0, 0.5),
            Position = UDim2.new(1, xOffset, 0.5, 0),
            Size = UDim2.fromOffset(22, 20),
            BackgroundColor3 = COLORS.off,
            BorderSizePixel = 0,
            Text = text,
            Font = Enum.Font.GothamBold,
            TextSize = 13,
            TextColor3 = COLORS.text,
            AutoButtonColor = false,
        }, row)
        new("UICorner", { CornerRadius = UDim.new(0, 4) }, b)
        return b
    end
    local prevBtn = arrow("<", -74)
    local nextBtn = arrow(">", -28)

    local function applyFromConfig()
        local current = tostring(Config[key])
        local found = 1
        for i = 1, #options do
            if tostring(options[i]) == current then found = i; break end
        end
        idx = found
        Config[key] = options[idx]
        valueLabel.Text = tostring(options[idx])
    end
    local function stepBy(delta)
        idx = idx + delta
        if idx < 1 then idx = #options end
        if idx > #options then idx = 1 end
        Config[key] = options[idx]
        valueLabel.Text = tostring(options[idx])
        saveConfig()
    end
    UI.connections[#UI.connections + 1] = prevBtn.MouseButton1Click:Connect(function() stepBy(-1) end)
    UI.connections[#UI.connections + 1] = nextBtn.MouseButton1Click:Connect(function() stepBy(1) end)
    applyFromConfig()
    UI.refreshers[#UI.refreshers + 1] = applyFromConfig
end

local function makeWeaponRow(parent)
    local row = makeRow(parent, 28)
    rowLabel(row, "Weapon", 86)
    local modes = {
        { key = "useMelee", label = "Melee" },
        { key = "useFruit", label = "Fruit" },
        { key = "useGun", label = "Gun" },
    }
    local buttons = {}
    local function refresh()
        for i = 1, #buttons do
            local active = Config[modes[i].key] == true
            buttons[i].BackgroundColor3 = active and COLORS.accent or COLORS.off
            buttons[i].TextColor3 = active and Color3.fromRGB(10, 14, 20) or COLORS.text
        end
    end
    for i = 1, #modes do
        local mode = modes[i]
        local b = new("TextButton", {
            AnchorPoint = Vector2.new(0, 0.5),
            Position = UDim2.new(0, 98 + (i - 1) * 53, 0.5, 0),
            Size = UDim2.fromOffset(50, 20),
            BackgroundColor3 = COLORS.off,
            BorderSizePixel = 0,
            Text = mode.label,
            Font = Enum.Font.GothamBold,
            TextSize = 11,
            TextColor3 = COLORS.text,
            AutoButtonColor = false,
        }, row)
        new("UICorner", { CornerRadius = UDim.new(0, 4) }, b)
        buttons[i] = b
        UI.connections[#UI.connections + 1] = b.MouseButton1Click:Connect(function()
            for j = 1, #modes do Config[modes[j].key] = (j == i) end
            refresh()
            saveConfig()
        end)
    end
    refresh()
    UI.refreshers[#UI.refreshers + 1] = refresh
end

function UI.refreshStart()
    if not UI.startBtn or not UI.startBtn.Parent then return end
    if State.running then
        UI.startBtn.Text = "STOP (" .. tostring(Config.keybind) .. ")"
        UI.startBtn.BackgroundColor3 = COLORS.danger
    elseif State.stopping then
        UI.startBtn.Text = "STOPPING..."
        UI.startBtn.BackgroundColor3 = COLORS.off
    else
        UI.startBtn.Text = "START (" .. tostring(Config.keybind) .. ")"
        UI.startBtn.BackgroundColor3 = COLORS.on
    end
end

function UI.updateStatus(fps)
    if not UI.statusLabel or not UI.statusLabel.Parent then return end
    local text = string.format("%s | FPS %d", tostring(State.currentTask), math.floor(fps or 0))
    if #text > 64 then text = string.sub(text, 1, 64) .. "..." end
    UI.statusLabel.Text = text
    if State.running then
        UI.statusDot.BackgroundColor3 = COLORS.on
    elseif State.stopping or State.rejoining then
        UI.statusDot.BackgroundColor3 = COLORS.accent
    else
        UI.statusDot.BackgroundColor3 = COLORS.muted
    end
    UI.refreshStart()
end

function UI.refreshAll()
    for i = 1, #UI.refreshers do pcall(UI.refreshers[i]) end
    pcall(UI.refreshStart)
end

-- CoreGui parenting can be blocked by the executor identity; gethui() and
-- PlayerGui are tried in order with a real parenting probe before committing.
local function getGuiParent()
    local candidates = {}
    local okCore, core = pcall(function() return game:GetService("CoreGui") end)
    if okCore and core then candidates[#candidates + 1] = core end
    if type(gethui) == "function" then
        local okH, hui = pcall(gethui)
        if okH and hui then candidates[#candidates + 1] = hui end
    end
    local lp = Players.LocalPlayer
    if lp then
        local pg = lp:FindFirstChildOfClass("PlayerGui")
        if not pg then
            local okW, res = pcall(function() return lp:WaitForChild("PlayerGui", 5) end)
            if okW then pg = res end
        end
        if pg then candidates[#candidates + 1] = pg end
    end
    for i = 1, #candidates do
        local c = candidates[i]
        local okT, test = pcall(function()
            local probe = Instance.new("ScreenGui")
            probe.Parent = c
            return probe
        end)
        if okT and test then
            pcall(function() test:Destroy() end)
            return c
        end
    end
    return nil
end

function UI.build()
    UI.refreshers = {}
    UI._order = 0
    local parent = getGuiParent()
    if not parent then
        warn("[BF-Autofarm] No GUI parent (CoreGui/gethui/PlayerGui) available")
        return nil
    end
    local old = parent:FindFirstChild(UI_NAME)
    if old then pcall(function() old:Destroy() end) end

    local gui = new("ScreenGui", {
        Name = UI_NAME,
        ResetOnSpawn = false,
        ZIndexBehavior = Enum.ZIndexBehavior.Sibling,
        DisplayOrder = 999999,
        Enabled = true,
    }, parent)
    UI.gui = gui

    local main = new("Frame", {
        Name = "Main",
        Size = UDim2.fromOffset(300, 0),
        AutomaticSize = Enum.AutomaticSize.Y,
        Position = UDim2.new(0, 24, 0, 24),
        BackgroundColor3 = COLORS.bg,
        BorderSizePixel = 0,
        ClipsDescendants = false,
    }, gui)
    UI.main = main
    new("UICorner", { CornerRadius = UDim.new(0, 8) }, main)
    new("UIStroke", { Color = Color3.fromRGB(52, 56, 66), Thickness = 1, ApplyStrokeMode = Enum.ApplyStrokeMode.Border }, main)

    local header = new("Frame", {
        Name = "Header",
        Size = UDim2.new(1, 0, 0, 34),
        BackgroundColor3 = COLORS.header,
        BorderSizePixel = 0,
    }, main)
    new("UICorner", { CornerRadius = UDim.new(0, 8) }, header)
    new("TextLabel", {
        BackgroundTransparency = 1,
        Position = UDim2.fromOffset(12, 0),
        Size = UDim2.new(1, -70, 1, 0),
        Text = "BLOX FRUITS AUTOFARM",
        Font = Enum.Font.GothamBold,
        TextSize = 13,
        TextColor3 = COLORS.text,
        TextXAlignment = Enum.TextXAlignment.Left,
    }, header)
    local closeBtn = new("TextButton", {
        AnchorPoint = Vector2.new(1, 0),
        Position = UDim2.new(1, -4, 0, 4),
        Size = UDim2.fromOffset(26, 26),
        BackgroundTransparency = 1,
        Text = "x",
        Font = Enum.Font.GothamBold,
        TextSize = 16,
        TextColor3 = COLORS.muted,
        AutoButtonColor = false,
    }, header)
    UI.connections[#UI.connections + 1] = closeBtn.MouseButton1Click:Connect(function()
        pcall(function() Teardown.full() end)
    end)

    local content = new("Frame", {
        Name = "Content",
        Position = UDim2.fromOffset(0, 34),
        Size = UDim2.new(1, 0, 0, 0),
        AutomaticSize = Enum.AutomaticSize.Y,
        BackgroundTransparency = 1,
    }, main)
    new("UIPadding", {
        PaddingLeft = UDim.new(0, 10),
        PaddingRight = UDim.new(0, 10),
        PaddingTop = UDim.new(0, 8),
        PaddingBottom = UDim.new(0, 10),
    }, content)
    new("UIListLayout", {
        Padding = UDim.new(0, 6),
        SortOrder = Enum.SortOrder.LayoutOrder,
        HorizontalAlignment = Enum.HorizontalAlignment.Center,
    }, content)

    -- Module toggles
    makeToggle(content, "Auto Quest", "autoQuest")
    makeToggle(content, "Auto Collect", "autoCollect")
    makeToggle(content, "Auto Sell", "autoSell")
    makeToggle(content, "Safe Teleport", "safeTeleport")
    makeWeaponRow(content)

    -- Sliders
    makeSlider(content, "Radius", "radius", 20, 400, 10, function(v) return tostring(math.floor(tonumber(v) or 0)) end)
    makeSlider(content, "Attack Delay", "attackDelay", 0.05, 1.0, 0.05, function(v) return string.format("%.2fs", tonumber(v) or 0) end)
    makeSlider(content, "TP Delay", "teleportDelay", 0.1, 2.0, 0.1, function(v) return string.format("%.1fs", tonumber(v) or 0) end)

    -- Selectors
    makeSelector(content, "Island", "island", Quests.islands())
    makeSelector(content, "Enemy", "enemy", Quests.enemies())

    -- Start/Stop
    local startBtn = new("TextButton", {
        Size = UDim2.new(1, -20, 0, 32),
        LayoutOrder = nextOrder(),
        BackgroundColor3 = COLORS.on,
        BorderSizePixel = 0,
        Text = "START",
        Font = Enum.Font.GothamBold,
        TextSize = 14,
        TextColor3 = COLORS.text,
        AutoButtonColor = false,
    }, content)
    new("UICorner", { CornerRadius = UDim.new(0, 6) }, startBtn)
    UI.startBtn = startBtn
    UI.connections[#UI.connections + 1] = startBtn.MouseButton1Click:Connect(function()
        if State.running then Farm.stop() else Farm.start() end
    end)

    -- Status bar
    local statusRow = makeRow(content, 24)
    local statusDot = new("Frame", {
        Position = UDim2.fromOffset(8, 8),
        Size = UDim2.fromOffset(8, 8),
        BackgroundColor3 = COLORS.muted,
        BorderSizePixel = 0,
    }, statusRow)
    new("UICorner", { CornerRadius = UDim.new(1, 0) }, statusDot)
    local statusLabel = new("TextLabel", {
        BackgroundTransparency = 1,
        Position = UDim2.fromOffset(22, 0),
        Size = UDim2.new(1, -26, 1, 0),
        Text = "Idle | FPS 0",
        Font = Enum.Font.Gotham,
        TextSize = 11,
        TextColor3 = COLORS.muted,
        TextXAlignment = Enum.TextXAlignment.Left,
        TextTruncate = Enum.TextTruncate.AtEnd,
    }, statusRow)
    UI.statusDot = statusDot
    UI.statusLabel = statusLabel

    -- Header dragging
    local dragging, dragStart, startPos = false, nil, nil
    UI.connections[#UI.connections + 1] = header.InputBegan:Connect(function(input)
        if input.UserInputType == Enum.UserInputType.MouseButton1 or input.UserInputType == Enum.UserInputType.Touch then
            dragging = true
            dragStart = input.Position
            startPos = main.Position
            local conn
            conn = input.Changed:Connect(function()
                if input.UserInputState == Enum.UserInputState.End then
                    dragging = false
                    if conn then pcall(function() conn:Disconnect() end) end
                end
            end)
        end
    end)
    UI.connections[#UI.connections + 1] = UserInputService.InputChanged:Connect(function(input)
        if dragging and (input.UserInputType == Enum.UserInputType.MouseMovement or input.UserInputType == Enum.UserInputType.Touch) then
            local delta = input.Position - dragStart
            main.Position = UDim2.new(startPos.X.Scale, startPos.X.Offset + delta.X, startPos.Y.Scale, startPos.Y.Offset + delta.Y)
        end
    end)

    State.ui = UI
    UI.refreshAll()

    -- FPS meter + status refresh thread (yields every 0.1s; ends when GUI is destroyed)
    local frames, lastTime, fps = 0, os.clock(), 0
    local fpsConn = RunService.RenderStepped:Connect(function()
        frames = frames + 1
    end)
    UI.connections[#UI.connections + 1] = fpsConn
    task.spawn(function()
        local lastUpdate = os.clock()
        while State.ui == UI and UI.gui and UI.gui.Parent do
            task.wait(0.1)
            local now = os.clock()
            if now - lastUpdate >= FPS_UPDATE_INTERVAL then
                local dt = now - lastTime
                if dt > 0 then fps = frames / dt end
                frames = 0
                lastTime = now
                lastUpdate = now
                pcall(UI.updateStatus, fps)
            end
        end
    end)

    return gui
end

-- ============================================================================
-- Anti-AFK / Auto-Rejoin / Character binding / Teardown / Boot
-- ============================================================================
local function sendVirtualKey(keyCode)
    local pressed = pcall(function() VirtualUser:SendKeyEvent(keyCode, true) end)
    task.wait(0.04)
    pcall(function() VirtualUser:SendKeyEvent(keyCode, false) end)
    if not pressed then
        local okV, vk = pcall(function() return keyCode.Value end)
        if okV and vk then
            pcall(function() VirtualUser:SendKeyEvent(vk, true) end)
            task.wait(0.04)
            pcall(function() VirtualUser:SendKeyEvent(vk, false) end)
        end
    end
end

local function simulateActivity()
    pcall(function() VirtualUser:CaptureController() end)
    local cam = Workspace.CurrentCamera
    local clickPos = Vector2.new(0, 0)
    if cam then
        local vs = cam.ViewportSize
        clickPos = Vector2.new(vs.X * 0.5, vs.Y * 0.5)
    end
    pcall(function() VirtualUser:ClickButton1(clickPos) end)
    local hum = Utils.getHumanoid()
    if hum and hum.Health > 0 then
        local dir = Vector3.new(Utils.randomFloat(-1, 1), 0, Utils.randomFloat(-1, 1))
        if dir.Magnitude > 0.05 then
            pcall(function() hum:Move(dir.Unit, false) end)
            task.wait(0.12)
            pcall(function() hum:Move(Vector3.zero, false) end)
        end
        sendVirtualKey(Enum.KeyCode.Space)
    end
end

local function scheduleRejoin(reason)
    if State.rejoining or State.destroyed then return end
    State.rejoining = true
    State.running = false
    State.currentTask = "Disconnected (" .. tostring(reason) .. ") — reconnecting"
    pcall(UI.refreshStart)
    task.spawn(function()
        task.wait(REJOIN_DELAY)
        for attempt = 1, REJOIN_RETRIES do
            local ok, err = pcall(function()
                TeleportService:Teleport(PLACE_ID)
            end)
            if ok then
                print("[BF-Autofarm] Reconnect teleport requested (attempt " .. attempt .. ")")
                State.rejoining = false
                return
            end
            warn("[BF-Autofarm] Reconnect attempt " .. attempt .. " failed: " .. tostring(err))
            task.wait(REJOIN_RETRY_DELAY)
        end
        State.rejoining = false
        State.currentTask = "Reconnect failed"
        pcall(UI.refreshStart)
    end)
end

local function bindCharacter(char)
    if not char then return end
    State.character = char
    State.trackedAlive = {}
    State.nextAttackAt = 0
    State.nextTeleportAt = 0
    State.attackWarnedNoTool = false

    for i = #State.charConnections, 1, -1 do
        pcall(function() State.charConnections[i]:Disconnect() end)
    end
    State.charConnections = {}

    local hum = char:FindFirstChildOfClass("Humanoid")
    local root = char:FindFirstChild("HumanoidRootPart")
    if hum then
        State.humanoid = hum
        State.charConnections[#State.charConnections + 1] = hum.Died:Connect(function()
            State.currentTask = "Respawning..."
            State.trackedAlive = {}
        end)
    end
    if root then
        State.root = root
        if not State.safeCFrame then State.safeCFrame = root.CFrame end
    end

    -- Parts can stream in a bit later on slower clients; ensureCharacter also polls them.
    task.spawn(function()
        local okH, h = pcall(function() return char:WaitForChild("Humanoid", 5) end)
        local okR, r = pcall(function() return char:WaitForChild("HumanoidRootPart", 5) end)
        if State.character == char then
            if okH and h then State.humanoid = h end
            if okR and r then
                State.root = r
                if not State.safeCFrame then State.safeCFrame = r.CFrame end
            end
        end
    end)
end

function Teardown.full()
    if State.destroyed then return end
    State.destroyed = true
    State.running = false
    State.stopping = true

    -- One-shot return to the saved safe CFrame; the farm thread aborts on State.running=false.
    local root = Utils.getRoot()
    if root and State.safeCFrame then
        pcall(function() root.CFrame = State.safeCFrame end)
    end

    for i = #State.persistentConnections, 1, -1 do
        pcall(function() State.persistentConnections[i]:Disconnect() end)
    end
    State.persistentConnections = {}
    for i = #State.farmConnections, 1, -1 do
        pcall(function() State.farmConnections[i]:Disconnect() end)
    end
    State.farmConnections = {}
    for i = #State.charConnections, 1, -1 do
        pcall(function() State.charConnections[i]:Disconnect() end)
    end
    State.charConnections = {}
    for i = #UI.connections, 1, -1 do
        pcall(function() UI.connections[i]:Disconnect() end)
    end
    UI.connections = {}

    if UI.gui then pcall(function() UI.gui:Destroy() end) end
    UI.gui = nil
    State.ui = nil
    State.uiRefresh = nil
    if ENV.BloxFruitsAutofarmConfig == Config then ENV.BloxFruitsAutofarmConfig = nil end
    print("[BF-Autofarm] teardown complete")
end

-- ============================================================================
-- Boot
-- ============================================================================
-- Auto-executors can fire during the loading screen before LocalPlayer exists.
-- Without it there is no PlayerGui to parent into and no CharacterAdded to bind.
local bootWait = 0
while not Players.LocalPlayer and bootWait < 15 do
    task.wait(0.25)
    bootWait = bootWait + 0.25
end

State.destroyed = false
loadConfig()
sanitizeConfig()
ENV.BloxFruitsAutofarmConfig = Config

Remotes.init()

local okUI, uiErr = pcall(UI.build)
if not okUI then
    warn("[BF-Autofarm] UI build failed: " .. tostring(uiErr))
end
State.uiRefresh = function()
    if State.ui then pcall(UI.refreshStart) end
end

-- If the first UI build missed its parent (LocalPlayer/PlayerGui arrived late),
-- the next character spawn rebuilds it; UI.build is idempotent and clears old copies.
local function onCharacter(char)
    bindCharacter(char)
    if not UI.gui then
        local okB, errB = pcall(UI.build)
        if not okB then
            warn("[BF-Autofarm] UI build failed: " .. tostring(errB))
        else
            pcall(UI.refreshAll)
            pcall(UI.refreshStart)
        end
    end
end

local lp = Players.LocalPlayer
if lp then
    State.persistentConnections[#State.persistentConnections + 1] = lp.CharacterAdded:Connect(onCharacter)
    if lp.Character then onCharacter(lp.Character) end
    State.persistentConnections[#State.persistentConnections + 1] = lp.AncestryChanged:Connect(function(_, parent)
        if parent == nil then scheduleRejoin("LocalPlayer removed") end
    end)
    local okIdle, idled = pcall(function() return lp.Idled end)
    if okIdle and idled then
        State.persistentConnections[#State.persistentConnections + 1] = idled:Connect(function()
            task.spawn(function()
                State.lastInputTime = os.clock()
                pcall(simulateActivity)
            end)
        end)
    end
else
    warn("[BF-Autofarm] LocalPlayer is nil at boot — script stays loaded, re-inject after joining a server")
end

State.persistentConnections[#State.persistentConnections + 1] = Players.PlayerRemoving:Connect(function(player)
    local current = Players.LocalPlayer
    if current ~= nil and player == current then
        scheduleRejoin("PlayerRemoving")
    elseif current == nil and lp ~= nil and player == lp then
        scheduleRejoin("PlayerRemoving")
    end
end)

State.persistentConnections[#State.persistentConnections + 1] = UserInputService.InputBegan:Connect(function(input, processed)
    State.lastInputTime = os.clock()
    if processed then return end
    local ok, kc = pcall(function() return Enum.KeyCode[Config.keybind] end)
    if ok and kc and input.KeyCode == kc then
        if State.running then
            Farm.stop()
        else
            Farm.start()
        end
    end
end)

State.persistentConnections[#State.persistentConnections + 1] = UserInputService.InputChanged:Connect(function()
    State.lastInputTime = os.clock()
end)

-- Anti-AFK thread: yields every 5s; fires only after ANTI_AFK_INTERVAL without input.
task.spawn(function()
    while not State.destroyed do
        task.wait(5)
        if not State.destroyed and os.clock() - State.lastInputTime >= ANTI_AFK_INTERVAL then
            State.lastInputTime = os.clock()
            local ok, err = pcall(simulateActivity)
            if not ok then Utils.warnOnce("antiafk", "Anti-AFK error: " .. tostring(err)) end
        end
    end
end)

print("[BF-Autofarm] loaded | level " .. tostring(Remotes.getLevel()) .. " | toggle: " .. tostring(Config.keybind))
