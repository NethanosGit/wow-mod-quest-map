-- Quest targets that move: creatures that patrol, wander far or have several spawn points. For the
-- quests you track, the server (mod-quest-map's O request) says where the nearest target of each
-- open objective is now, and a star marks it on the world map and the minimap (QuestMap.lua draws
-- the minimap's). It is asked again every few seconds, and soon after a quest's progress changes.
--
-- QuestMapAPI.FollowQuest keeps a TomTom waypoint on one quest's target as it moves. DragonUI's
-- objective tracker calls it when it sets a quest's waypoint; for a quest without a moving target
-- the tracker's own waypoint stays as it is.

local _, ns = ...

local MAPS = QuestMapAreas or {}       -- area -> { map, left, right, top, bottom }
local PREFIX = "QMP"
local STAR = "Interface\\TargetingFrame\\UI-RaidTargetingIcon_1"
local SCALE = 1.1                      -- of the other icons' size
local MARKER_EVERY = 12                -- seconds between asks for the markers
local FOLLOW_EVERY = 4                 -- ... while a waypoint follows a target
local AFTER_CHANGE = 1                 -- after progress changes, for the server to catch up
local TIMEOUT = 5                      -- an unanswered request may be repeated after this
local RETRY = 3                        -- after "busy"
local MOVE = 15                        -- yards a target moves before its waypoint follows
local STEP = 0.25                      -- seconds between checks
local LIVE, SPAWN, RESPAWN = 0, 1, 2   -- the state of a target, as the server sends it
local STATE_TEXT = {
    [LIVE] = "Here now",
    [SPAWN] = "At its spawn point (nobody is near it)",
    [RESPAWN] = "Dead: respawns here",
}

local targets = {}             -- the last answer's rows
local incoming = {}            -- request id -> the rows being received
local waiting, waitUntil = nil, 0
local nextAsk, requests = 0, 0
local unsupported = false      -- the server's module has no O request
local version = 0
local spots = {}               -- area (minimap: -area - 1) -> its markers, the same table until they change
local titles = {}              -- quest id -> title
local lastSignature
local follow                   -- { quest, title, static, live, entry, area, x, y }
local removing = false         -- this add-on is removing a waypoint itself
local hooked = false
local zones = {}               -- area -> { continent, zone }, as TomTom takes them

-- Targets -------------------------------------------------------------------------------------

local function unescape(text)
    return (text:gsub("%%(%x%x)", function(hex) return string.char(tonumber(hex, 16)) end))
end

local function changed()
    version = version + 1
    wipe(spots)
end

-- A place on a zone map, east and south in yards.
local function yards(map, x, y)
    return -(map[2] + x * (map[3] - map[2])), -(map[4] + y * (map[5] - map[4]))
end

local function questTitle(questID)
    for index = 1, GetNumQuestLogEntries() do
        local title, _, _, _, header, _, _, _, id = GetQuestLogTitle(index)
        if not header and id == questID then return title end
    end
end

-- The quests to ask about: those tracked, when markers are on, and the one followed.
local function questList()
    local ids, seen = {}, {}
    local function add(id, title)
        if id and id > 0 and not seen[id] then
            seen[id] = true
            ids[#ids + 1] = id
            titles[id] = title or titles[id]
        end
    end
    if ns.db.objectiveMarkers then
        for i = 1, GetNumQuestWatches() do
            local index = GetQuestIndexForWatch(i)
            if index then
                local title, _, _, _, _, _, _, _, id = GetQuestLogTitle(index)
                add(id, title)
            end
        end
    end
    if follow then add(follow.quest, follow.title) end
    return ids
end

-- What the tracked quests' objectives stand at, to ask again soon after it changes.
local function signature()
    local parts = {}
    for i = 1, GetNumQuestWatches() do
        local index = GetQuestIndexForWatch(i)
        if index then
            local _, _, _, _, _, _, _, _, id = GetQuestLogTitle(index)
            parts[#parts + 1] = tostring(id)
            for j = 1, GetNumQuestLeaderBoards(index) do
                parts[#parts + 1] = GetQuestLogLeaderBoard(j, index) or ""
            end
        end
    end
    return table.concat(parts, ";")
end

local function ask()
    local ids = questList()
    if #ids == 0 then
        if #targets > 0 then
            targets = {}
            changed()
        end
        return
    end
    requests = requests + 1
    waiting, waitUntil = "obj" .. requests, GetTime() + TIMEOUT
    SendAddonMessage(PREFIX, "O:" .. waiting .. ":" .. table.concat(ids, ","), "WHISPER", UnitName("player"))
end

-- Following -----------------------------------------------------------------------------------

local function tomTom()
    return TomTom and TomTom.AddZWaypoint and TomTom.RemoveWaypoint and TomTom
end

local function drop(uid)
    if not (uid and tomTom()) then return end
    removing = true
    pcall(TomTom.RemoveWaypoint, TomTom, uid)
    removing = false
end

local function stopFollowing()
    if not follow then return end
    drop(follow.live)
    follow = nil
end

-- A waypoint taken away by TomTom (arrived) or by hand ends the following.
local function hookTomTom()
    if hooked or not tomTom() then return end
    hooked = true
    hooksecurefunc(TomTom, "RemoveWaypoint", function(_, uid)
        if removing or not follow then return end
        if uid == follow.live then
            follow = nil
        elseif uid == follow.static then
            follow.static = nil
        end
    end)
end

-- The continent and zone TomTom takes for a zone map. Looking them up moves the world map, so
-- not while it is open: the waypoint then waits for the next answer. SetMapByID takes the
-- WorldMapArea id itself, one less than GetCurrentMapAreaID() gives back; the map it lands on is
-- checked to be the one asked for.
local function zoneOf(area)
    local known = zones[area]
    if known then return known[1], known[2] end
    if WorldMapFrame:IsShown() then return end
    local c, z
    for _, id in ipairs({ area, area + 1 }) do
        SetMapByID(id)
        if GetCurrentMapAreaID() - 1 == area then
            c, z = GetCurrentMapContinent(), GetCurrentMapZone()
            break
        end
    end
    SetMapToCurrentZone()
    if c and c > 0 and z and z > 0 then
        zones[area] = { c, z }
        return c, z
    end
end

local function updateFollow()
    if not follow then return end
    if follow.live and TomTom and TomTom.IsValidWaypoint and not TomTom:IsValidWaypoint(follow.live) then
        follow = nil
        return
    end

    -- Of the quest's targets, one that is alive before one waiting to respawn, then the nearest.
    local px, py, mapId = ns.PlayerPosition()
    local best, bestScore
    for _, target in ipairs(targets) do
        if target.quest == follow.quest then
            local map, score = MAPS[target.area], 1e9
            if map and px and map[1] == mapId then
                local tx, ty = yards(map, target.x, target.y)
                score = (tx - px) ^ 2 + (ty - py) ^ 2
            end
            if target.state == RESPAWN then score = score + 1e12 end
            if not bestScore or score < bestScore then best, bestScore = target, score end
        end
    end
    if not best then
        -- The server only tells of the player's own continent: on another, the waypoint stays as
        -- long as the quest does.
        local map = follow.live and MAPS[follow.area]
        if map and mapId ~= map[1] and questTitle(follow.quest) then return end
        -- No open objective of the quest has a target that moves (any more).
        stopFollowing()
        return
    end
    if not tomTom() then return end

    -- The waypoint stays until the target has moved far enough to matter.
    if follow.live and follow.entry == best.entry and follow.area == best.area then
        local map = MAPS[best.area]
        if map then
            local ax, ay = yards(map, follow.x, follow.y)
            local bx, by = yards(map, best.x, best.y)
            if (ax - bx) ^ 2 + (ay - by) ^ 2 < MOVE * MOVE then return end
        end
    end

    local c, z = zoneOf(best.area)
    if not c then return end
    local text = follow.title and (follow.title .. ": " .. best.name) or best.name
    -- Not persistent, on the minimap and world map, TomTom's own callbacks, no chat line.
    local uid = TomTom:AddZWaypoint(c, z, best.x * 100, best.y * 100, text, false, true, true, nil, true)
    if not uid then return end
    if TomTom.SetCrazyArrow then
        local arrow = TomTom.profile and TomTom.profile.arrow
        TomTom:SetCrazyArrow(uid, arrow and arrow.arrival or 15, text)
    end
    -- The tracker's waypoint goes once the first live one is up: one arrow, one target.
    drop(follow.live)
    drop(follow.static)
    follow.static = nil
    follow.live, follow.entry, follow.area, follow.x, follow.y = uid, best.entry, best.area, best.x, best.y
end

QuestMapAPI = QuestMapAPI or {}

-- Keeps a TomTom waypoint on the quest's moving target. staticUid: the waypoint the caller set
-- for the quest, removed once this one has a target of its own, or nil.
function QuestMapAPI.FollowQuest(questID, staticUid)
    if not (ns.db and ns.db.followArrow) or unsupported or not questID then return end
    hookTomTom()
    if follow then
        -- Set again, or another quest: start over. Another quest's own waypoint stays.
        drop(follow.live)
        if follow.quest == questID and follow.static ~= staticUid then drop(follow.static) end
    end
    follow = { quest = questID, title = questTitle(questID), static = staticUid }
    -- Ask now: an answer under way doesn't hold this quest.
    waiting, nextAsk = nil, 0
end

-- Markers -------------------------------------------------------------------------------------

local function describe(tip, list)
    tip:ClearLines()
    for i, target in ipairs(list) do
        if i > 1 then tip:AddLine(" ") end
        tip:AddLine(target.name, 1, 0.82, 0)
        if target.title then tip:AddLine(target.title, 1, 1, 1) end
        tip:AddLine(STATE_TEXT[target.state] or "", 0.7, 0.7, 0.7)
    end
    tip:Show()
end

local function spotEnter(pin)
    GameTooltip:SetOwner(pin, "ANCHOR_LEFT")
    describe(GameTooltip, pin.spot.list)
end

-- Whether RareMap.lua shows a skull for the creature on the area, on the minimap or the world
-- map: it has the patrol path there, so no star. The waypoint still follows it.
local function rareShown(area, entry, minimap)
    if not ns.char.rares or (minimap and not ns.char.rareMinimap) then return false end
    for _, spawn in ipairs(ns.RareSpawns(area) or {}) do
        if spawn[1] == entry then return true end
    end
    return false
end

-- The markers on an area: one for each place, listing every quest that wants what is there.
-- The world map's and the minimap's lists differ only in which rares they leave out.
local function spotsFor(area, minimap)
    -- What the rares show changes the markers too.
    local rares = ns.RareVersion() .. tostring(ns.char.rares) .. tostring(ns.char.rareMinimap)
    if spots.rares ~= rares then
        wipe(spots)
        spots.rares = rares
    end
    local key = minimap and -area - 1 or area
    local list = spots[key]
    if list then return list end
    list = {}
    local byPlace = {}
    local parent = ns.ParentOf(area)
    for _, target in ipairs(targets) do
        local x, y = target.x, target.y
        if parent and target.area == parent then
            x, y = ns.FromParent(area, x, y, 1)
        elseif target.area ~= area then
            x = nil
        end
        if x and not rareShown(area, target.entry, minimap) then
            local place = target.entry .. ":" .. target.x .. ":" .. target.y
            local spot = byPlace[place]
            if not spot then
                spot = { x = x, y = y, list = {}, texture = STAR, crop = 0, scale = SCALE,
                    enter = spotEnter, alpha = target.state == RESPAWN and 0.5 or 1 }
                byPlace[place] = spot
                list[#list + 1] = spot
            end
            spot.list[#spot.list + 1] = target
        end
    end
    spots[key] = list
    return list
end

-- The minimap's markers on an area, or nil. The same table until they change.
function ns.ObjectiveSpots(area)
    if not ns.db.objectiveMarkers or #targets == 0 then return end
    local list = spotsFor(area, true)
    return #list > 0 and list or nil
end

-- World map -----------------------------------------------------------------------------------

local pool, used = {}, 0
local drawn = {}

-- The tooltip DragonUI's map pins use. The full screen world map without it hides UIParent,
-- and GameTooltip with it.
local function mapTooltip()
    return UIParent:IsVisible() and GameTooltip or WorldMapTooltip
end

local function pinEnter(self)
    local tip = mapTooltip()
    tip:SetOwner(self, "ANCHOR_RIGHT")
    describe(tip, self.list)
end

local function pinLeave(self)
    local tip = mapTooltip()
    if tip:GetOwner() == self then tip:Hide() end
end

local function acquire(index)
    local pin = pool[index]
    if not pin then
        pin = CreateFrame("Button", nil, WorldMapButton)
        pin.texture = pin:CreateTexture(nil, "OVERLAY")
        pin.texture:SetAllPoints(pin)
        pin.texture:SetTexture(STAR)
        pin:SetScript("OnEnter", pinEnter)
        pin:SetScript("OnLeave", pinLeave)
        pool[index] = pin
    end
    return pin
end

local function draw(area, scale)
    local count = 0
    if ns.db.objectiveMarkers then
        local width, height = WorldMapButton:GetWidth() * scale, WorldMapButton:GetHeight() * scale
        local size = ns.db.mapSize * SCALE
        for _, spot in ipairs(spotsFor(area)) do
            count = count + 1
            local pin = acquire(count)
            pin.list = spot.list
            pin:SetAlpha(spot.alpha)
            pin:SetScale(1 / scale)
            pin:SetWidth(size)
            pin:SetHeight(size)
            -- Above the rares' skulls, below the quest givers.
            pin:SetFrameLevel(WorldMapButton:GetFrameLevel() + 2)
            pin:ClearAllPoints()
            pin:SetPoint("CENTER", WorldMapButton, "TOPLEFT", math.floor(spot.x * width + 0.5),
                -math.floor(spot.y * height + 0.5))
            pin:Show()
        end
    end
    for index = count + 1, used do pool[index]:Hide() end
    used = count
end

local function updateWorld()
    local area = ns.MapKey()
    local map = DragonUI and DragonUI.WorldMap
    local scale = map and map.canvasScale or 1
    local d = drawn
    local rares = ns.RareVersion() .. tostring(ns.char.rares)
    if area ~= d.area or scale ~= d.scale or version ~= d.version or rares ~= d.rares
        or ns.db.mapSize ~= d.size or ns.db.objectiveMarkers ~= d.shown or WorldMapButton:GetWidth() ~= d.width then
        d.area, d.scale, d.version, d.rares = area, scale, version, rares
        d.size, d.shown, d.width = ns.db.mapSize, ns.db.objectiveMarkers, WorldMapButton:GetWidth()
        draw(area, scale)
    end
end

-- Server --------------------------------------------------------------------------------------

local function receive(message)
    local command, id, rest = message:match("^(%u+):([^:]*):?(.*)$")
    if not (id and id:match("^obj")) then return end
    if command == "OR" then
        incoming[id] = {}
    elseif command == "OD" then
        local list = incoming[id]
        if not list then return end
        for row in rest:gmatch("[^;]+") do
            local quest, objective, entry, area, x, y, state, name =
                row:match("^(%d+),(%d+),(%d+),(%d+),(%d+),(%d+),(%d+),(.*)$")
            if quest then
                list[#list + 1] = { quest = tonumber(quest), objective = tonumber(objective),
                    entry = tonumber(entry), area = tonumber(area), x = tonumber(x) / 10000,
                    y = tonumber(y) / 10000, state = tonumber(state), name = unescape(name) }
            end
        end
    elseif command == "OE" then
        local list = incoming[id]
        incoming[id] = nil
        if not list or id ~= waiting then return end
        waiting = nil
        for _, target in ipairs(list) do target.title = titles[target.quest] end
        targets = list
        changed()
        updateFollow()
    elseif command == "ERR" and id == waiting then
        incoming[id], waiting = nil, nil
        if rest == "busy" then
            nextAsk = GetTime() + RETRY
        elseif rest == "unknown" then
            -- The server's module is older than this add-on.
            unsupported = true
            stopFollowing()
            targets = {}
            changed()
        end
    end
end

local elapsedSince = 0
local function update(_, elapsed)
    elapsedSince = elapsedSince + elapsed
    if elapsedSince < STEP then return end
    elapsedSince = 0
    if unsupported or not (ns.db.objectiveMarkers or follow) then
        if #targets > 0 then
            targets = {}
            changed()
        end
        return
    end
    -- Instances answer with nothing: wait outside, keeping what was followed.
    if IsInInstance() or ns.ServerOff() then return end
    local now = GetTime()
    if waiting and now < waitUntil then return end
    waiting = nil
    if now >= nextAsk then
        nextAsk = now + (follow and FOLLOW_EVERY or MARKER_EVERY)
        ask()
    end
end

-- /qm targets
function ns.PrintTargets(say)
    if unsupported then return say("the server's mod-quest-map has no O request (update the module).") end
    if #targets == 0 then
        say("no moving targets for the quests you track.")
    end
    for _, target in ipairs(targets) do
        say(("%s: %s - %s, map %d at %.1f, %.1f."):format(target.title or target.quest, target.name,
            STATE_TEXT[target.state] or "?", target.area, target.x * 100, target.y * 100))
    end
    if follow then
        say(("Following %s: %s."):format(follow.title or follow.quest,
            follow.live and "waypoint on its target" or "no moving target placed yet"))
    end
end

-- Setup ---------------------------------------------------------------------------------------

function ns.HookObjectives()
    if ns.db.objectiveMarkers == nil then ns.db.objectiveMarkers = true end
    if ns.db.followArrow == nil then ns.db.followArrow = true end

    local ticker = CreateFrame("Frame")
    ticker:SetScript("OnUpdate", update)
    local world = CreateFrame("Frame", nil, WorldMapButton)
    world:SetScript("OnUpdate", updateWorld)

    local events = CreateFrame("Frame")
    events:RegisterEvent("CHAT_MSG_ADDON")
    events:RegisterEvent("QUEST_LOG_UPDATE")
    events:RegisterEvent("QUEST_WATCH_UPDATE")
    events:SetScript("OnEvent", function(_, event, prefix, message, _, sender)
        if event == "CHAT_MSG_ADDON" then
            if prefix == PREFIX and sender == UnitName("player") then receive(message) end
            return
        end
        local now = signature()
        if now ~= lastSignature then
            lastSignature = now
            nextAsk = math.min(nextAsk, GetTime() + AFTER_CHANGE)
        end
    end)
end
