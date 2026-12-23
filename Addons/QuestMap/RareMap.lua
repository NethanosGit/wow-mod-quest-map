-- Rare creatures on the world map: a skull at the spawn point each rare that is alive is up at,
-- as the server says, with its patrol path (Rares.lua) in red while the skull is hovered. A killed
-- one has none until it respawns. QuestMap.lua puts the same skulls on the minimap.

local _, ns = ...

-- entry -> { name, min level, max level, rare elite, creature type }
local INFO = QuestMapRareInfo or {}
local DATA = QuestMapRares or {}     -- area -> { { entry, x, y, path, ... }, ... }
local ALIVE = "Interface\\AddOns\\QuestMap\\textures\\rares\\icon_skull"
local CROP = 0.22                    -- the clear border cut from each side of the icons
local SCALE = 1.25                   -- of the other world map icons' size
local MERGE = 0.7                    -- spawn points closer than this many icon sizes share an icon
local COLOR = { 1, 0.08, 0.05, 0.3 }  -- the last number is the opacity; red reads heavier than gold
-- creature_template.type; the ones not listed aren't named.
local TYPES = { "Beast", "Dragonkin", "Demon", "Elemental", "Giant", "Undead", "Humanoid", "Critter",
    "Mechanical", [11] = "Totem" }
local PREFIX = "QMP"
local DELAY = 0.2                    -- before asking, so flipping through maps asks once
local TIMEOUT = 5                    -- an unanswered request may be repeated after this
local RETRY = 1.5                    -- after "busy"
local MAP_AGE = 30                   -- seconds an answer serves the world map
local OPEN_AGE = 5                   -- ... and on opening the map
local MINIMAP_AGE = 60               -- ... and the minimap, before asking again
local STEP = 0.05                    -- seconds between checks of what the map shows
local MATCH = 25                     -- a spawn point of Rares.lua this close, in 1/10000 of the map,
                                     -- is the one the server names

local floor = math.floor

local layer = ns.NewLayer(WorldMapButton)
local pool, used = {}, 0
local drawn = {}                     -- what the pins were last drawn for
local shapes = {}                    -- path string -> prepared polylines
local dirty = true
local hovered                        -- the pin under the cursor
local answers = {}                   -- area -> { time, spawns, signature }
local incoming = {}                  -- request id -> the answer being received
local asked = {}                     -- area -> when a request for it counts as lost
local holdUntil, requests = 0, 0
local shownArea, shownAt
local elapsedSince = 0
local spots = {}                     -- area -> its skulls on the minimap
local SAME_SPOT = 20                 -- spawns this close, in 1/10000 of the map, share one there

-- Settings -----------------------------------------------------------------------------------

function ns.RefreshRares()
    dirty = true
    wipe(spots)
end

function ns.SetRaresShown(shown)
    ns.char.rares = shown
    ns.RefreshRares()
end

function ns.RaresMenuEntry()
    return {
        text = "Show Rares",
        checked = function() return ns.char.rares end,
        keepShown = true,
        func = function() ns.SetRaresShown(not ns.char.rares) end,
    }
end

-- Server -------------------------------------------------------------------------------------

local version = 0
function ns.RareVersion() return version end

local function unescape(text)
    return (text:gsub("%%(%x%x)", function(hex) return string.char(tonumber(hex, 16)) end))
end

-- The spawn points rares are up at on the area, as { entry, x, y, path, ... } rows, or nil.
function ns.RareSpawns(area)
    local answer = answers[area]
    return answer and answer.spawns
end

-- The row of Rares.lua for a spawn point the server named, for its paths; one of its own when
-- Rares.lua doesn't have it.
local function spawnRow(area, entry, x, y)
    local best, bestSq
    for _, spawn in ipairs(DATA[area] or {}) do
        if spawn[1] == entry then
            local dx, dy = spawn[2] - x, spawn[3] - y
            local distanceSq = dx * dx + dy * dy
            if distanceSq <= MATCH * MATCH and (not bestSq or distanceSq < bestSq) then
                best, bestSq = spawn, distanceSq
            end
        end
    end
    return best or { entry, x, y }
end

-- Whether an area can have rares: Rares.lua lists some, or it is a dungeon or cave, which only the
-- server knows about.
local function hasRares(area)
    return DATA[area] or ns.IsDungeon(area) or (QuestMapSubMaps or {})[area]
end

local function ensure(area, maxAge)
    local now, answer = GetTime(), answers[area]
    if ns.ServerOff() or now < holdUntil or (answer and now - answer.time < maxAge) or (asked[area] and now < asked[area]) then
        return
    end
    -- An answer that never came in is given up.
    for id, waiting in pairs(incoming) do
        if waiting.area == area then incoming[id] = nil end
    end
    asked[area] = now + TIMEOUT
    requests = requests + 1
    SendAddonMessage(PREFIX, "R:rare" .. requests .. ":" .. area, "WHISPER", UnitName("player"))
end

-- Answers older than `age` seconds are asked for again.
local function expire(age)
    local limit = GetTime() - age
    for _, answer in pairs(answers) do
        if answer.time <= limit then answer.time = -MAP_AGE end
    end
end

local function receive(message)
    local command, id, rest = message:match("^(%u+):([^:]*):?(.*)$")
    if command == "RR" then
        local area = tonumber(rest:match("^(%d+)"))
        if area then incoming[id] = { area = area, list = {}, rows = {} } end
    elseif command == "RD" then
        local answer = incoming[id]
        if not answer then return end
        for row in rest:gmatch("[^;]+") do
            local entry, x, y = row:match("^(%d+),(%d+),(%d+)$")
            if entry then
                answer.list[#answer.list + 1] = row
                answer.rows[#answer.rows + 1] = { tonumber(entry), tonumber(x), tonumber(y) }
            else
                -- A dungeon's rare, which Rares.lua doesn't describe.
                local low, high, elite, kind, name
                entry, low, high, elite, kind, name = row:match("^N,(%d+),(%d+),(%d+),(%d),(%d+),(.*)$")
                if entry then
                    INFO[tonumber(entry)] = { unescape(name), tonumber(low), tonumber(high), elite == "1", tonumber(kind) }
                end
            end
        end
    elseif command == "RE" then
        local answer = incoming[id]
        if not answer then return end
        incoming[id] = nil
        asked[answer.area] = nil
        table.sort(answer.list)
        local signature = table.concat(answer.list, ",")
        local old = answers[answer.area]
        if old and old.signature == signature then
            old.time = GetTime()
            return
        end
        local spawns = {}
        for i, row in ipairs(answer.rows) do spawns[i] = spawnRow(answer.area, row[1], row[2], row[3]) end
        answers[answer.area] = { time = GetTime(), spawns = spawns, signature = signature }
        version = version + 1
        ns.RefreshRares()
    elseif command == "ERR" and rest == "busy" and id:match("^rare") then
        wipe(asked)
        holdUntil = GetTime() + RETRY
    end
end

-- Paths --------------------------------------------------------------------------------------

-- A path string ("x,y,x,y;x,y,..." in 1/10000 of the map) as polylines ready to draw.
local function prepare(route, w, h, width)
    local cache = shapes[route]
    if cache and cache.w == w and cache.h == h and cache.width == width then return cache end
    cache = { w = w, h = h, width = width }
    for part in route:gmatch("[^;]+") do
        local points = {}
        for x, y in part:gmatch("(%-?%d+),(%-?%d+)") do
            points[#points + 1], points[#points + 2] = x / 10000 * w, y / 10000 * h
        end
        cache[#cache + 1] = ns.Prepare(points, width)
    end
    shapes[route] = cache
    return cache
end

-- Draws the paths of the hovered pin's spawn points, or of every pin when they're always shown.
local function drawPaths()
    local frame = layer.frame
    ns.Begin(layer)
    frame:SetFrameLevel(WorldMapButton:GetFrameLevel() + 1)
    local w, h = frame:GetWidth(), frame:GetHeight()
    local width = ns.db.width * UIParent:GetEffectiveScale() / frame:GetEffectiveScale()
    local margin = width * 0.8
    local shape = layer.shape
    shape.left, shape.right, shape.top, shape.bottom = margin, w - margin, margin, h - margin

    local done = {}
    local function add(pin)
        for _, spawn in ipairs(pin.spawns) do
            for i = 4, #spawn do
                local route = spawn[i]
                if not done[route] then
                    done[route] = true
                    local cache = prepare(route, w, h, width)
                    for r = 1, #cache do
                        ns.Add(layer, INFO[spawn[1]][1], route, cache[r], #cache[r], width, COLOR)
                    end
                end
            end
        end
    end
    if ns.db.rarePaths then
        for i = 1, used do add(pool[i]) end
    elseif hovered then
        add(hovered)
    end
    ns.Finish(layer)
end

-- Tooltip ------------------------------------------------------------------------------------

-- The tooltip DragonUI's map pins use. The full screen world map without it hides UIParent,
-- and GameTooltip with it.
local function mapTooltip()
    return UIParent:IsVisible() and GameTooltip or WorldMapTooltip
end

-- Lists the rares of these spawn points of the area in a tooltip.
local function describe(tip, spawns, area)
    tip:ClearLines()
    local listed = {}
    for _, spawn in ipairs(spawns) do
        local entry = spawn[1]
        if not listed[entry] then
            listed[entry] = true
            local name, low, high, elite, kind = unpack(INFO[entry] or { "Rare", "?", "?", false })
            local level = low == high and low or (low .. "-" .. high)
            tip:AddLine(name, 0, 0.44, 0.87)
            tip:AddLine(TYPES[kind] and ("Level %s %s"):format(level, TYPES[kind])
                or ("Level %s"):format(level), 1, 1, 1)
            tip:AddLine(elite and "Rare Elite" or "Rare", 0.8, 0.8, 0.8)
            ns.AddRareQuestLines(tip, entry, area)
        end
    end
    tip:Show()
end

local function pinEnter(self)
    hovered = self
    drawPaths()
    local tip = mapTooltip()
    tip:SetOwner(self, "ANCHOR_RIGHT")
    describe(tip, self.spawns, drawn.area)
end

local function pinLeave(self)
    if hovered == self then
        hovered = nil
        drawPaths()
    end
    local tip = mapTooltip()
    if tip:GetOwner() == self then tip:Hide() end
end

local function acquire(index)
    local pin = pool[index]
    if not pin then
        pin = CreateFrame("Button", nil, WorldMapButton)
        pin.texture = pin:CreateTexture(nil, "OVERLAY")
        pin.texture:SetAllPoints(pin)
        pin:SetScript("OnEnter", pinEnter)
        pin:SetScript("OnLeave", pinLeave)
        pool[index] = pin
    end
    return pin
end

local function draw(area, scale)
    local items = {}
    local width, height = WorldMapButton:GetWidth() * scale, WorldMapButton:GetHeight() * scale
    local size = ns.db.mapSize * SCALE
    local reach = size * MERGE
    local answer, spawns = answers[area], {}
    if ns.char.rares and answer then
        -- One that is a dungeon's boss too has that skull (BossMap.lua).
        for _, spawn in ipairs(answer.spawns) do
            if not ns.HasBossSkull(area, spawn[1]) then spawns[#spawns + 1] = spawn end
        end
        for _, spawn in ipairs(spawns) do
            local px, py = spawn[2] / 10000 * width, spawn[3] / 10000 * height
            local home
            for _, item in ipairs(items) do
                local dx, dy = item.px - px, item.py - py
                if dx * dx + dy * dy < reach * reach then
                    home = item
                    break
                end
            end
            if home then
                home.spawns[#home.spawns + 1] = spawn
            else
                items[#items + 1] = { px = px, py = py, spawns = { spawn } }
            end
        end
    end

    hovered = nil
    for index, item in ipairs(items) do
        local pin = acquire(index)
        pin.spawns = item.spawns
        pin.texture:SetTexture(ALIVE)
        pin.texture:SetTexCoord(CROP, 1 - CROP, CROP, 1 - CROP)
        pin:SetScale(1 / scale)
        pin:SetWidth(size)
        pin:SetHeight(size)
        -- Above the service icons, below the quest givers.
        pin:SetFrameLevel(WorldMapButton:GetFrameLevel() + 2)
        pin:ClearAllPoints()
        pin:SetPoint("CENTER", WorldMapButton, "TOPLEFT", floor(item.px + 0.5), -floor(item.py + 0.5))
        pin:Show()
    end
    for index = #items + 1, used do pool[index]:Hide() end
    used = #items

    -- A redraw under the cursor doesn't fire OnEnter again.
    local focus = GetMouseFocus()
    for index = 1, used do
        if pool[index] == focus then return pinEnter(focus) end
    end
    drawPaths()
end

local function update(_, elapsed)
    -- A new map is drawn at once; the rest is checked every STEP.
    local area = ns.MapKey()
    elapsedSince = elapsedSince + elapsed
    if elapsedSince < STEP and not dirty and area == drawn.area then return end
    elapsedSince = 0
    local map = DragonUI and DragonUI.WorldMap
    local scale = map and map.canvasScale or 1
    local size = ns.db.mapSize
    if ns.char.rares and hasRares(area) then
        if area ~= shownArea then shownArea, shownAt = area, GetTime() end
        if GetTime() - shownAt >= DELAY then ensure(area, MAP_AGE) end
    else
        shownArea = nil
    end
    local width, effective, line = WorldMapButton:GetWidth(), layer.frame:GetEffectiveScale(), ns.db.width
    if dirty or area ~= drawn.area or size ~= drawn.size or scale ~= drawn.scale
        or width ~= drawn.width or effective ~= drawn.effective or line ~= drawn.line then
        dirty = false
        drawn.area, drawn.size, drawn.scale = area, size, scale
        drawn.width, drawn.effective, drawn.line = width, effective, line
        draw(area, scale)
    end
end

-- Minimap ------------------------------------------------------------------------------------

local function spotEnter(pin)
    GameTooltip:SetOwner(pin, "ANCHOR_LEFT")
    describe(GameTooltip, pin.spot.spawns, pin.spot.area)
end

-- The skulls the minimap shows on an area, or nil. The same table until they change. Asks the
-- server which rares are alive when the answer at hand is old.
function ns.RareSpots(area)
    if not (ns.char.rares and ns.char.rareMinimap and hasRares(area)) then return end
    ensure(area, MINIMAP_AGE)
    if not answers[area] then return end
    local list = spots[area]
    if not list then
        list = {}
        for _, spawn in ipairs(answers[area].spawns) do
            local home
            for _, spot in ipairs(list) do
                local first = spot.spawns[1]
                if math.abs(first[2] - spawn[2]) < SAME_SPOT and math.abs(first[3] - spawn[3]) < SAME_SPOT then
                    home = spot
                    break
                end
            end
            if home then
                home.spawns[#home.spawns + 1] = spawn
            else
                list[#list + 1] = { x = spawn[2] / 10000, y = spawn[3] / 10000, spawns = { spawn },
                    crop = CROP, scale = SCALE, enter = spotEnter, area = area }
            end
        end
        for _, spot in ipairs(list) do spot.texture = ALIVE end
        spots[area] = list
    end
    return list
end

-- Setup --------------------------------------------------------------------------------------

function ns.HookRares()
    ns.char.rares = ns.char.rares or false
    ns.db.rarePaths = ns.db.rarePaths or false
    if ns.char.rareMinimap == nil then ns.char.rareMinimap = true end
    ns.char.rareKills = nil                       -- kills are no longer tracked

    local frame = CreateFrame("Frame", nil, WorldMapButton)
    frame:SetScript("OnUpdate", update)
    -- Rares die and respawn while the map is closed.
    frame:SetScript("OnShow", function() expire(OPEN_AGE) end)
    local events = CreateFrame("Frame")
    events:RegisterEvent("CHAT_MSG_ADDON")
    events:RegisterEvent("PLAYER_ENTERING_WORLD")
    events:SetScript("OnEvent", function(_, event, prefix, message, _, sender)
        if event == "PLAYER_ENTERING_WORLD" then
            expire(0) -- another run of a dungeon has other rares
        elseif prefix == PREFIX and sender == UnitName("player") then receive(message) end
    end)
end
