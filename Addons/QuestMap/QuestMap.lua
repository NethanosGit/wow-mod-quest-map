-- QuestMap: quest giver icons on the minimap, and the paths of moving quest givers on the world
-- map and the minimap. (The world map's icons are DragonUI's pins, restyled in Icons.lua.) The
-- world map's outlines of quest item drops (DropMap.lua) and of treasure chests
-- (TreasureMap.lua) are drawn here too.
--
-- The paths are precomputed (Data.lua). Which givers have a quest for you comes from the server
-- module mod-quest-map. The world map is redrawn only when what it shows changes; the minimap
-- only when you move, turn or zoom with something in reach. Curves are computed once per scale.

local _, ns = ...

local DATA = QuestMapData or {}
local MAPS = QuestMapAreas or {}   -- area -> { map, left, right, top, bottom }
-- Maps with a map per floor (Dalaran, dungeons) are listed once for each, under ns.PlaceKey(area, floor).
for area, floors in pairs(QuestMapFloors or {}) do
    for level, bounds in pairs(floors) do MAPS[ns.PlaceKey(area, level)] = bounds end
end

local PREFIX = "QMP"
local REPEATABLE, TRIVIAL = 1, 2 -- quest row flags
local DELAY = 0.2          -- before asking, so flipping through maps asks once
local TIMEOUT = 5          -- an unanswered request may be repeated after this
local RETRY = 1.5          -- after "busy"
local MAP_AGE = 30         -- seconds an answer serves the world map
local MINIMAP_AGE = 300    -- ... and the minimap, before asking again
local STEP = 0.05          -- seconds between checks
local LOCATE_MIN, LOCATE_MAX = 5, 60 -- seconds between tries to find the map the player is on
local COLOR = { 1, 0.72, 0, 0.5 }
local HIGHLIGHT = { 0.93, 0.46, 0.13, 0.8 }

-- Yards across the minimap at each zoom level.
local OUTDOORS = { [0] = 1400 / 3, 400, 1000 / 3, 800 / 3, 200, 400 / 3 }
local INDOORS = { [0] = 300, 240, 180, 120, 80, 50 }

-- DragonUI's round mask is inset and narrower across the top: its outline, around the centre.
local DRAGONUI_MASK = "interface\\addons\\dragonui\\textures\\minimap\\uiminimapmask.tga"
local OUTLINE = {
    0.89965, 0, 0.83521, 0.34596, 0.63815, 0.63815, 0.34302, 0.82813,
    0, 0.89749, -0.34302, 0.82813, -0.63391, 0.63391, -0.83304, 0.34506,
    -0.89749, 0, -0.81228, -0.33646, -0.60985, -0.60985, -0.32536, -0.78550,
    0, -0.86452, 0.32536, -0.78550, 0.60985, -0.60985, 0.81894, -0.33922,
}

local abs, cos, floor, sin, sqrt = math.abs, math.cos, math.floor, math.sin, math.sqrt
local tonumber, GetTime = tonumber, GetTime

local db
local answers = {}         -- area -> { time, givers = { {x, y, name, trivial, quests}, ... } }
local incoming = {}        -- request id -> the answer being received
local asked = {}           -- area -> when a request for it counts as lost
local holdUntil = 0        -- no requests before this
local requests = 0
local sent = {}            -- request id -> when it was sent
local invalidated = -1     -- when the quests last changed

local decoded = {}         -- route string -> runs of {x, y, ...} in 0-1
local worldShapes = {}     -- route string -> prepared polylines for the world map
local shownArea, shownAt
local drawnScale, drawnWidth, drawnHeight

local homeArea             -- the key of the map the player is on: its area, or a floor of one
local homeFile             -- ... and its name, with the floor, as DragonUI keys its entrances
local rehome = true
local nextLocate = 0
local locateWait = 0
local miniRoutes = {}      -- the home area's paths in yards
local miniStale = true
local miniPins, pinsUsed = {}, 0
local pinsDrawn = {}       -- what they were last placed from
local servicePins, servicesUsed = {}, 0
local servicesDrawn = {}
local floorPins, floorUsed = {}, 0
local floorDrawn = {}
local spotPins, spotsUsed = {}, 0  -- the minimap's rare skulls and treasure chests
local spotsDrawn = {}              -- what they were last placed from
local indoors, zooming = false, false
local last = {}            -- what the minimap was last drawn from
local maskEdges, maskKey = {}, nil

local world = ns.NewLayer(WorldMapButton)
local mini = ns.NewLayer(Minimap)

local tooltip = CreateFrame("GameTooltip", "QuestMapTooltip", UIParent, "GameTooltipTemplate")
local hoveredKey, hoveredLayer

-- Size of one screen unit in a frame's units.
local function pixelScale(frame)
    return UIParent:GetEffectiveScale() / frame:GetEffectiveScale()
end

local opacities = {}       -- route -> how far a quest item drop's path has faded in, 0 to 1
local faded = {}           -- scratch: a colour at such an opacity

local function colorOf(key)
    local color = key == hoveredKey and HIGHLIGHT or COLOR
    local opacity = opacities[key]
    if not opacity or opacity == 1 then return color end
    faded[1], faded[2], faded[3], faded[4] = color[1], color[2], color[3], color[4] * opacity
    return faded
end

-- Reads the opacity of each drop and treasure outline to show, calling add(name, route) once for
-- each. Quests dropped by the same creatures share their paths: the most visible one counts.
local function dropPaths(area, add)
    wipe(opacities)
    local function visit(name, route, opacity)
        local known = opacities[route]
        opacities[route] = math.max(known or 0, opacity)
        if not known and add then add(name, route) end
    end
    ns.EachDropPath(area, visit)
    ns.EachTreasurePath(area, visit)
end

-- Which paths --------------------------------------------------------------------------------

local function decode(route)
    local runs = decoded[route]
    if not runs then
        runs = {}
        for part in route:gmatch("[^;]+") do
            local run = {}
            for value in part:gmatch("%-?%d+") do
                run[#run + 1] = tonumber(value) / 10000
            end
            runs[#runs + 1] = run
        end
        decoded[route] = runs
    end
    return runs
end

-- The data's routes for a server pin. The neighbouring keys cover a rounding difference.
local function lookup(area, x, y)
    for dx = 0, 2 do
        for dy = 0, 2 do
            -- offsets 0, 1, -1
            local found = area[(x + (dx == 2 and -1 or dx)) * 100000 + y + (dy == 2 and -1 or dy)]
            if found then return found end
        end
    end
end

local englishNames = GetLocale() == "enUS" or GetLocale() == "enGB"

-- Calls add(name, route) for each path of a giver on the area with a quest to show.
local function eachRoute(areaId, add)
    -- A starting zone's paths are listed for the zone it is part of.
    local parent = ns.ParentOf(areaId)
    local area, answer = DATA[parent or areaId], answers[areaId]
    if not (db.enabled and area and answer) then return end
    local done = {}
    for _, giver in ipairs(answer.givers) do
        if db.trivial or not giver.trivial then
            local x, y = giver.x, giver.y
            if parent then x, y = ns.ToParent(areaId, x, y) end
            local found = lookup(area, x, y)
            if found then
                for i = 1, #found, 2 do
                    local name, route = found[i], found[i + 1]
                    if parent then route = ns.RouteFromParent(areaId, route) end
                    -- Another creature can share the spot. Names only compare in English.
                    if not done[route] and (not englishNames or name == giver.name) then
                        done[route] = true
                        add(giver.name, route)
                    end
                end
            end
        end
    end
end

-- World map ----------------------------------------------------------------------------------

local function drawWorld()
    local frame = world.frame
    ns.Begin(world)
    -- The level moves when another add-on reparents the map; pins sit above this one.
    frame:SetFrameLevel(WorldMapButton:GetFrameLevel() + 1)
    local w, h, scale = frame:GetWidth(), frame:GetHeight(), frame:GetEffectiveScale()
    drawnScale, drawnWidth, drawnHeight = scale, w, h
    local width = db.width * pixelScale(frame)
    local margin = width * 0.8

    local shape = world.shape
    shape.left, shape.right, shape.top, shape.bottom = margin, w - margin, margin, h - margin

    local function add(name, route)
        local cache = worldShapes[route]
        if not cache or cache.w ~= w or cache.h ~= h or cache.width ~= width then
            cache = { w = w, h = h, width = width }
            for r, run in ipairs(decode(route)) do
                local points = {}
                for i = 1, #run, 2 do
                    points[i], points[i + 1] = run[i] * w, run[i + 1] * h
                end
                cache[r] = ns.Prepare(points, width)
            end
            worldShapes[route] = cache
        end
        for r = 1, #cache do
            ns.Add(world, name, route, cache[r], #cache[r], width, colorOf(route))
        end
    end
    wipe(opacities) -- the givers' paths are drawn whole
    eachRoute(shownArea, add)
    dropPaths(shownArea, add)
    -- A path shared by several drops was added at the first one's opacity.
    for route in pairs(opacities) do ns.Recolor(world, route, colorOf(route)) end
    ns.Finish(world)
end

-- Minimap ------------------------------------------------------------------------------------

local function buildMiniRoutes()
    miniStale = false
    last.x = nil
    miniRoutes = {}
    local map = MAPS[homeArea]
    if not map then return end
    local left, spanX = map[2], map[3] - map[2]
    local top, spanY = map[4], map[5] - map[4]
    eachRoute(homeArea, function(name, route)
        local entry = { name = name, key = route, minX = math.huge, minY = math.huge,
            maxX = -math.huge, maxY = -math.huge }
        for r, run in ipairs(decode(route)) do
            local points = {}
            for i = 1, #run, 2 do
                -- East and south, in yards: world y runs westward and world x northward.
                local x, y = -(left + run[i] * spanX), -(top + run[i + 1] * spanY)
                points[i], points[i + 1] = x, y
                entry.minX, entry.maxX = math.min(entry.minX, x), math.max(entry.maxX, x)
                entry.minY, entry.maxY = math.min(entry.minY, y), math.max(entry.maxY, y)
            end
            entry[r] = points
        end
        miniRoutes[#miniRoutes + 1] = entry
    end)
end

local function setHome()
    SetMapToCurrentZone()
    local area = ns.MapKey()
    local level = GetCurrentMapDungeonLevel()
    homeFile = (GetMapInfo() or "") .. (level > 0 and level or "")
    rehome = false
    if area ~= homeArea then
        homeArea = area
        miniStale = true
    end
end

local lastPlace = {}       -- the player's place when it was last known

-- While the world map shows another zone the client doesn't tell where the player is: still at the
-- last place known, until they move.
local function lastPosition()
    if not WorldMapFrame:IsShown() or GetUnitSpeed("player") > 0 then lastPlace.x = nil end
    if lastPlace.x then return lastPlace.x, lastPlace.y, lastPlace.map end
end

-- The player's place, east and south in yards, and the map (continent or dungeon) it is on. The
-- client only tells it as a position on whatever map is selected.
local function playerPosition()
    if not WorldMapFrame:IsShown() and (rehome or ns.MapKey() ~= homeArea) then
        setHome()
    end
    local x, y = GetPlayerMapPosition("player")
    if x == 0 and y == 0 then
        -- Off the selected map: on another floor of a dungeon now, which no event tells of. Looked
        -- up at once, and ever less often while there is no map to find.
        if not WorldMapFrame:IsShown() and GetTime() >= nextLocate then
            locateWait = math.min(math.max(locateWait * 2, LOCATE_MIN), LOCATE_MAX)
            nextLocate = GetTime() + locateWait
            setHome()
        end
        return lastPosition()
    end
    nextLocate, locateWait = 0, 0
    local map = MAPS[ns.MapKey()]
    if not map then return lastPosition() end
    lastPlace.x, lastPlace.y, lastPlace.map =
        -(map[2] + x * (map[3] - map[2])), -(map[4] + y * (map[5] - map[4])), map[1]
    return lastPlace.x, lastPlace.y, lastPlace.map
end
ns.PlayerPosition = playerPosition

-- Which of the two zoom tables applies: the client doesn't say whether the minimap is indoors.
local function updateIndoors()
    if zooming then return end
    zooming = true
    local zoom = Minimap:GetZoom()
    if GetCVar("minimapZoom") == GetCVar("minimapInsideZoom") then
        Minimap:SetZoom(zoom < 2 and zoom + 1 or zoom - 1)
    end
    indoors = tonumber(GetCVar("minimapZoom")) ~= Minimap:GetZoom()
    Minimap:SetZoom(zoom)
    zooming = false
end

local function minimapMask()
    local module = DragonUI and DragonUI.MinimapModule
    local path = module and module.activeMask
    return type(path) == "string" and path:lower():gsub("/", "\\") == DRAGONUI_MASK
end

-- Half planes of the mask outline, each moved in by the line's margin.
local function edgesFor(w, h, margin)
    local key = w * 1e6 + h * 1e3 + margin
    if key ~= maskKey then
        maskKey, maskEdges = key, {}
        local n = #OUTLINE
        for i = 1, n, 2 do
            local j = (i + 1) % n + 1
            local x, y = (OUTLINE[i] + 1) * w / 2, (OUTLINE[i + 1] + 1) * h / 2
            local dx, dy = (OUTLINE[j] - OUTLINE[i]) * w / 2, (OUTLINE[j + 1] - OUTLINE[i + 1]) * h / 2
            local m = #maskEdges
            maskEdges[m + 1], maskEdges[m + 2] = -dy, dx
            maskEdges[m + 3] = dy * x - dx * y - margin * sqrt(dx * dx + dy * dy)
        end
    end
    return maskEdges
end

local scratch = {}

local function clearMini()
    if mini.itemCount > 0 then
        ns.Begin(mini)
        ns.Finish(mini)
    end
    last.x = nil
end

local function drawMini()
    if miniStale then buildMiniRoutes() end
    if #miniRoutes == 0 or not db.minimap then
        clearMini()
        return
    end
    local px, py, mapId = playerPosition()
    if not px or mapId ~= MAPS[homeArea][1] then
        clearMini()
        return
    end

    local frame = mini.frame
    local w, h = frame:GetWidth(), frame:GetHeight()
    local yards = (indoors and INDOORS or OUTDOORS)[Minimap:GetZoom()]
    if not yards or w <= 0 or h <= 0 then return end
    local k = w / yards -- units per yard
    local facing = GetCVar("rotateMinimap") == "1" and GetPlayerFacing() or 0
    local scale = pixelScale(frame)
    local width = db.width * scale
    local square = GetMinimapShape and GetMinimapShape() == "SQUARE"
    local masked = not square and minimapMask()

    -- Nothing to do until something moves by a visible amount.
    if last.x and abs(px - last.x) * k < 0.3 and abs(py - last.y) * k < 0.3 and abs(facing - last.facing) < 0.01
        and k == last.k and width == last.width and square == last.square and masked == last.masked then
        return
    end
    last.x, last.y, last.facing, last.k, last.width, last.square, last.masked =
        px, py, facing, k, width, square, masked

    local margin = width * 0.8
    local shape = mini.shape
    shape.left, shape.right, shape.top, shape.bottom = margin, w - margin, margin, h - margin
    shape.cx, shape.cy = w / 2, h / 2
    shape.radius = not square and not masked and math.min(w, h) / 2 - margin or nil
    shape.edges = masked and edgesFor(w, h, margin) or nil
    shape.hole = 9 * scale + width -- the player arrow

    ns.Begin(mini)
    local reach = yards * 0.75 -- covers a square minimap's corners
    local c, s = cos(facing), sin(facing)
    local ox, oy = px * k, py * k
    local halfW, halfH = w / 2, h / 2
    for _, entry in ipairs(miniRoutes) do
        local dx = px < entry.minX and entry.minX - px or px > entry.maxX and px - entry.maxX or 0
        local dy = py < entry.minY and entry.minY - py or py > entry.maxY and py - entry.maxY or 0
        if dx * dx + dy * dy < reach * reach then
            if entry.k ~= k or entry.width ~= width then
                entry.k, entry.width, entry.shapes = k, width, {}
                for r = 1, #entry do
                    local points = {}
                    for i = 1, #entry[r] do points[i] = entry[r][i] * k end
                    entry.shapes[r] = ns.Prepare(points, width)
                end
            end
            for r = 1, #entry.shapes do
                local points = entry.shapes[r]
                local count = #points
                for i = 1, count, 2 do
                    local x, y = points[i] - ox, points[i + 1] - oy
                    scratch[i], scratch[i + 1] = x * c - y * s + halfW, x * s + y * c + halfH
                end
                ns.Add(mini, entry.name, entry.key, scratch, count, width, colorOf(entry.key))
            end
        end
    end
    ns.Finish(mini)
end

-- Minimap icons ------------------------------------------------------------------------------

-- Whether icons last placed as `d` says would move by a visible amount or show something else;
-- if so, d is brought up to date. a, b and c are whatever else they were placed from.
local function changed(d, px, py, facing, k, size, square, round, a, b, c)
    if d.x and abs(px - d.x) * k < 0.3 and abs(py - d.y) * k < 0.3 and abs(facing - d.facing) < 0.01
        and k == d.k and size == d.size and square == d.square and round == d.round
        and a == d.a and b == d.b and c == d.c then
        return false
    end
    d.x, d.y, d.facing, d.k, d.size, d.square, d.round, d.a, d.b, d.c = px, py, facing, k, size, square, round, a, b, c
    return true
end

-- The quests of a giver that the settings let the minimap show.
local function shownQuests(giver)
    local shown = {}
    for _, quest in ipairs(giver.quests) do
        if (db.trivial or floor(quest.flags / TRIVIAL) % 2 == 0)
            and (db.repeatable or floor(quest.flags / REPEATABLE) % 2 == 0) then
            shown[#shown + 1] = quest
        end
    end
    return shown
end

local function pinEnter(self)
    GameTooltip:SetOwner(self, "ANCHOR_LEFT")
    GameTooltip:SetText(self.name, 1, 1, 1)
    for _, quest in ipairs(self.list) do
        local color = GetQuestDifficultyColor(quest.level)
        GameTooltip:AddLine(format("|T%s:14:14|t %s[%d] %s", ns.QuestIcon(quest), ns.QuestTag(quest), quest.level, quest.title),
            color.r, color.g, color.b)
    end
    GameTooltip:Show()
end

local function pinLeave(self)
    if GameTooltip:GetOwner() == self then GameTooltip:Hide() end
end

local function miniPin(index)
    local pin = miniPins[index]
    if not pin then
        pin = CreateFrame("Frame", nil, Minimap)
        pin.icon = pin:CreateTexture(nil, "OVERLAY")
        pin.icon:SetAllPoints(pin)
        pin:EnableMouse(true)
        pin:SetScript("OnEnter", pinEnter)
        pin:SetScript("OnLeave", pinLeave)
        miniPins[index] = pin
    end
    return pin
end

-- Hides the pins from this one on.
local function hidePins(from)
    for i = from, pinsUsed do miniPins[i]:Hide() end
    pinsUsed = from - 1
    pinsDrawn.x = nil
end

local function drawPins()
    local answer, map = answers[homeArea], MAPS[homeArea]
    if not (db.pins and answer and map) then return hidePins(1) end
    local px, py, mapId = playerPosition()
    if not px or mapId ~= map[1] then return hidePins(1) end

    local w, h = Minimap:GetWidth(), Minimap:GetHeight()
    local yards = (indoors and INDOORS or OUTDOORS)[Minimap:GetZoom()]
    if not yards or w <= 0 or h <= 0 then return end
    local k = w / yards
    local facing = GetCVar("rotateMinimap") == "1" and GetPlayerFacing() or 0
    local c, s = cos(facing), sin(facing)
    local size = db.minimapSize * pixelScale(Minimap)
    local square = GetMinimapShape and GetMinimapShape() == "SQUARE"
    -- DragonUI's mask is inset: keep the icons inside its narrowest part.
    local radius = math.min(w, h) / 2 * (minimapMask() and 0.86 or 1) - size * 0.3
    if not changed(pinsDrawn, px, py, facing, k, size, square, radius, answer, db.trivial, db.repeatable) then return end

    local count = 0
    for _, giver in ipairs(answer.givers) do
        local dx = (-(map[2] + giver.x / 10000 * (map[3] - map[2])) - px) * k
        local dy = (-(map[4] + giver.y / 10000 * (map[5] - map[4])) - py) * k
        local x, y = dx * c - dy * s, dx * s + dy * c
        local inside
        if square then
            inside = abs(x) <= w / 2 - size * 0.3 and abs(y) <= h / 2 - size * 0.3
        else
            inside = x * x + y * y <= radius * radius
        end
        if inside then
            local list = shownQuests(giver)
            if #list > 0 then
                count = count + 1
                local pin = miniPin(count)
                local icon, rank = ns.PinIcon(list)
                local changed = pin.giver ~= giver
                pin.giver, pin.name, pin.list = giver, giver.name, list
                pin.icon:SetTexture(icon)
                pin:SetWidth(size)
                pin:SetHeight(size)
                pin:SetFrameLevel(Minimap:GetFrameLevel() + 12 - rank) -- better icons on top
                pin:ClearAllPoints()
                pin:SetPoint("CENTER", Minimap, "CENTER", x, -y)
                pin:Show()
                if changed and GameTooltip:GetOwner() == pin then GameTooltip:Hide() end
            end
        end
    end
    for i = count + 1, pinsUsed do miniPins[i]:Hide() end
    pinsUsed = count
end

local function hideServices(from)
    for i = from, servicesUsed do servicePins[i]:Hide() end
    servicesUsed = from - 1
    servicesDrawn.x = nil
end

local function drawServices()
    local map = MAPS[homeArea]
    if not (ns.char.serviceMinimap and map) then return hideServices(1) end
    local px, py, mapId = playerPosition()
    if not px or mapId ~= map[1] then return hideServices(1) end

    local w, h = Minimap:GetWidth(), Minimap:GetHeight()
    local yards = (indoors and INDOORS or OUTDOORS)[Minimap:GetZoom()]
    if not yards or w <= 0 or h <= 0 then return end
    local k = w / yards
    local facing = GetCVar("rotateMinimap") == "1" and GetPlayerFacing() or 0
    local c, s = cos(facing), sin(facing)
    local size = db.minimapSize * pixelScale(Minimap)
    local square = GetMinimapShape and GetMinimapShape() == "SQUARE"
    local radius = math.min(w, h) / 2 * (minimapMask() and 0.86 or 1) - size * 0.3
    local places, entrances = ns.PlacesShown(homeArea), ns.Entrances(homeFile)
    if not changed(servicesDrawn, px, py, facing, k, size, square, radius, places, entrances) then return end

    -- Placed first, in the minimap's units from its centre, so that trainers can be grouped.
    local items = {}
    local reach = math.max(w, h) / 2 + size * 4 -- further out, none can share an icon that shows
    local function add(shown)
        local place = shown.place
        local dx = (-(map[2] + place[2] / 10000 * (map[3] - map[2])) - px) * k
        local dy = (-(map[4] + place[3] / 10000 * (map[5] - map[4])) - py) * k
        local x, y = dx * c - dy * s, dx * s + dy * c
        if abs(x) < reach and abs(y) < reach then
            items[#items + 1] = { px = x, py = y, place = place, category = shown.category }
        end
    end
    for _, shown in ipairs(places) do add(shown) end
    for _, shown in ipairs(entrances) do add(shown) end

    local count = 0
    for _, item in ipairs(ns.GroupTrainers(items, size)) do
        local place, x, y = item.place, item.px, item.py
        local inside
        if square then
            inside = abs(x) <= w / 2 - size * 0.3 and abs(y) <= h / 2 - size * 0.3
        else
            inside = x * x + y * y <= radius * radius
        end
        if inside then
            count = count + 1
            local pin = servicePins[count]
            if not pin then
                pin = ns.NewServicePin(Minimap)
                servicePins[count] = pin
            end
            local changed = pin.place ~= place
            pin.place, pin.places, pin.label = place, item.places, item.category.label
            pin.texture:SetTexture(ns.PlaceIcon(item))
            pin:SetWidth(size)
            pin:SetHeight(size)
            pin:SetFrameLevel(Minimap:GetFrameLevel() + 3) -- below the quest givers
            pin:ClearAllPoints()
            pin:SetPoint("CENTER", Minimap, "CENTER", x, -y)
            pin:Show()
            if changed and GameTooltip:GetOwner() == pin then GameTooltip:Hide() end
        end
    end
    for i = count + 1, servicesUsed do servicePins[i]:Hide() end
    servicesUsed = count
end

-- Rares and treasure chests on the minimap --------------------------------------------------

local function hideSpots()
    for i = 1, spotsUsed do spotPins[i]:Hide() end
    spotsUsed = 0
    spotsDrawn.x = nil
end

local function spotEnter(self)
    self.spot.enter(self)
end

local function spotPin(index)
    local pin = spotPins[index]
    if not pin then
        -- Plain frames, so add-ons that gather the minimap's buttons leave them alone.
        pin = CreateFrame("Frame", nil, Minimap)
        pin.texture = pin:CreateTexture(nil, "OVERLAY")
        pin.texture:SetAllPoints(pin)
        pin:EnableMouse(true)
        pin:SetScript("OnEnter", spotEnter)
        pin:SetScript("OnLeave", pinLeave)
        spotPins[index] = pin
    end
    return pin
end

-- Their places come from RareMap.lua, TreasureMap.lua and Objectives.lua. The pins are moved
-- only when something has changed by a visible amount.
local function drawSpots()
    local map = MAPS[homeArea]
    if not map then return hideSpots() end
    local rares, chests, targets = ns.RareSpots(homeArea), ns.TreasureSpots(homeArea), ns.ObjectiveSpots(homeArea)
    if not (rares or chests or targets) then return hideSpots() end
    local px, py, mapId = playerPosition()
    if not px or mapId ~= map[1] then return hideSpots() end

    local w, h = Minimap:GetWidth(), Minimap:GetHeight()
    local yards = (indoors and INDOORS or OUTDOORS)[Minimap:GetZoom()]
    if not yards or w <= 0 or h <= 0 then return end
    local k = w / yards
    local facing = GetCVar("rotateMinimap") == "1" and GetPlayerFacing() or 0
    local size = db.minimapSize * pixelScale(Minimap)
    local square = GetMinimapShape and GetMinimapShape() == "SQUARE"
    local round = math.min(w, h) / 2 * (minimapMask() and 0.86 or 1)

    if not changed(spotsDrawn, px, py, facing, k, size, square, round, rares, chests, targets) then return end

    local c, s = cos(facing), sin(facing)
    local left, spanX, top, spanY = map[2], map[3] - map[2], map[4], map[5] - map[4]
    local level = Minimap:GetFrameLevel()
    local count = 0
    for index = 1, 3 do
        local list
        if index == 1 then list = rares elseif index == 2 then list = chests else list = targets end
        for _, spot in ipairs(list or {}) do
            local dx = (-(left + spot.x * spanX) - px) * k
            local dy = (-(top + spot.y * spanY) - py) * k
            local x, y = dx * c - dy * s, dx * s + dy * c
            local iconSize = size * spot.scale
            local inside
            if square then
                inside = abs(x) <= w / 2 - iconSize * 0.3 and abs(y) <= h / 2 - iconSize * 0.3
            else
                local radius = round - iconSize * 0.3
                inside = x * x + y * y <= radius * radius
            end
            if inside then
                count = count + 1
                local pin = spotPin(count)
                if pin.spot ~= spot then
                    pin.spot = spot
                    pin.texture:SetTexture(spot.texture)
                    pin.texture:SetTexCoord(spot.crop, 1 - spot.crop, spot.crop, 1 - spot.crop)
                    if GameTooltip:GetOwner() == pin then GameTooltip:Hide() end
                end
                pin:SetAlpha(spot.alpha or 1)
                pin:SetWidth(iconSize)
                pin:SetHeight(iconSize)
                pin:SetFrameLevel(level + 4) -- above the service icons, below the quest givers
                pin:ClearAllPoints()
                pin:SetPoint("CENTER", Minimap, "CENTER", x, -y)
                pin:Show()
            end
        end
    end
    for i = count + 1, spotsUsed do spotPins[i]:Hide() end
    spotsUsed = count
end

-- Asks the server for a map's quest givers, unless the answer at hand is recent enough.
local function ensure(area, maxAge)
    if not (area and MAPS[area]) then return end
    local now, answer = GetTime(), answers[area]
    if ns.ServerOff() or now < holdUntil or (answer and now - answer.time < maxAge) or (asked[area] and now < asked[area]) then
        return
    end
    asked[area] = now + TIMEOUT
    requests = requests + 1
    sent["path" .. requests] = now
    SendAddonMessage(PREFIX, "A:path" .. requests .. ":" .. area, "WHISPER", UnitName("player"))
end

-- World map icons on floor maps --------------------------------------------------------------

-- DragonUI draws quest givers on zone maps only, so those of a floor (Dalaran, dungeons) are drawn
-- here, following DragonUI's quest giver filters.

local function floorPinEnter(self)
    GameTooltip:SetOwner(self, "ANCHOR_RIGHT")
    GameTooltip:SetText(self.name, 1, 1, 1)
    for _, quest in ipairs(self.list) do
        local color = GetQuestDifficultyColor(quest.level)
        GameTooltip:AddLine(format("|T%s:14:14|t %s[%d] %s", ns.QuestIcon(quest), ns.QuestTag(quest), quest.level, quest.title),
            color.r, color.g, color.b)
    end
    GameTooltip:Show()
end

local icons = 0             -- goes up when the icons may have changed

local function drawFloor()
    local key, area, level = ns.MapKey()
    local map = DragonUI and DragonUI.WorldMap
    local config = map and map:Config() or {}
    local scale = map and map.canvasScale or 1
    local width, height = WorldMapButton:GetWidth() * scale, WorldMapButton:GetHeight() * scale

    local shown = ns.FloorMap(area, level) and config.questGivers ~= false
    if shown and GetTime() - shownAt >= DELAY then ensure(key, MAP_AGE) end
    if not shown and floorUsed == 0 then return end

    -- Drawn again only when something it is drawn from changes.
    local answer, size, d = shown and answers[key], db.mapSize, floorDrawn
    if answer == d.answer and width == d.width and height == d.height and scale == d.scale
        and size == d.size and icons == d.icons and config.trivialQuests == d.trivial
        and config.repeatableQuests == d.repeatable then
        return
    end
    d.answer, d.width, d.height, d.scale, d.size, d.icons, d.trivial, d.repeatable =
        answer, width, height, scale, size, icons, config.trivialQuests, config.repeatableQuests

    local items = {}
    if answer then
        for _, giver in ipairs(answer.givers) do
            local list = {}
            for _, quest in ipairs(giver.quests) do
                if (config.trivialQuests == true or floor(quest.flags / TRIVIAL) % 2 == 0)
                    and (config.repeatableQuests ~= false or floor(quest.flags / REPEATABLE) % 2 == 0) then
                    list[#list + 1] = quest
                end
            end
            if #list > 0 then
                items[#items + 1] = { px = giver.x / 10000 * width, py = giver.y / 10000 * height,
                    name = giver.name, list = list }
            end
        end
    end

    ns.Spread(items, size, width, height)
    for index, item in ipairs(items) do
        local pin = floorPins[index]
        if not pin then
            pin = CreateFrame("Button", nil, WorldMapButton)
            pin.texture = pin:CreateTexture(nil, "OVERLAY")
            pin.texture:SetAllPoints(pin)
            pin:SetScript("OnEnter", floorPinEnter)
            pin:SetScript("OnLeave", pinLeave)
            floorPins[index] = pin
        end
        pin.name, pin.list = item.name, item.list
        pin.texture:SetTexture((ns.PinIcon(item.list)))
        pin:SetScale(1 / scale)
        pin:SetWidth(size)
        pin:SetHeight(size)
        pin:SetFrameLevel(WorldMapButton:GetFrameLevel() + 3) -- above the service icons
        pin:ClearAllPoints()
        pin:SetPoint("CENTER", WorldMapButton, "TOPLEFT", item.px, -item.py)
        pin:Show()
    end
    for index = #items + 1, floorUsed do floorPins[index]:Hide() end
    floorUsed = #items
end

-- Hover --------------------------------------------------------------------------------------

local function updateHover()
    local focus = GetMouseFocus()
    -- Only over the bare map: pins and other buttons keep their own tooltips.
    local layer = focus == WorldMapButton and world or focus == Minimap and mini or nil
    local item
    if layer and layer.itemCount > 0 then
        local frame = layer.frame
        local scale = frame:GetEffectiveScale()
        local x, y = GetCursorPosition()
        x, y = x / scale - frame:GetLeft(), frame:GetTop() - y / scale
        item = ns.Nearest(layer, x, y, (db.width / 2 + 3) * pixelScale(frame))
    end
    local key = item and item.key
    if key == hoveredKey and (not key or layer == hoveredLayer) then return end

    if hoveredKey then
        local last = hoveredKey
        hoveredKey = nil
        ns.Recolor(world, last, colorOf(last))
        ns.Recolor(mini, last, colorOf(last))
        tooltip:Hide()
    end
    hoveredKey, hoveredLayer = key, layer
    if key then
        ns.Recolor(world, key, colorOf(key))
        ns.Recolor(mini, key, colorOf(key))
        -- The full screen world map hides UIParent, so there the tooltip belongs to the map.
        local parent = layer == world and WorldMapFrame or UIParent
        tooltip:SetParent(parent)
        tooltip:SetScale(UIParent:GetEffectiveScale() / parent:GetEffectiveScale())
        tooltip:SetFrameStrata("TOOLTIP")
        tooltip:SetOwner(layer.frame, "ANCHOR_CURSOR")
        tooltip:SetText(item.name)
        tooltip:Show()
    end
end

-- Server -------------------------------------------------------------------------------------

local function unescape(text)
    return (text:gsub("%%(%x%x)", function(hex) return string.char(tonumber(hex, 16)) end))
end

-- The world map's paths alone.
function ns.RedrawPaths()
    if world.frame:IsVisible() and shownArea then drawWorld() end
end

-- Drops what was worked out to draw a path that won't be shown again.
function ns.ForgetPath(route)
    decoded[route], worldShapes[route] = nil, nil
end

-- Recolours the drop and treasure outlines on the world map as they fade.
function ns.FadePaths()
    if not (world.frame:IsVisible() and shownArea) then return end
    dropPaths(shownArea)
    for route in pairs(opacities) do ns.Recolor(world, route, colorOf(route)) end
end

-- After a setting changed.
function ns.Redraw()
    ns.RedrawPaths()
    miniStale = true
    icons = icons + 1
    ns.RefreshWorldIcons()
end

-- Also reads answers another add-on asked for: they're the same list.
local function receive(message)
    ns.WatchServer(message)
    local command, id, rest = message:match("^(%u+):([^:]*):?(.*)$")
    if command == "AR" then
        local area = tonumber(rest:match("^(%d+)"))
        if area then incoming[id] = { area = area, givers = {}, byIndex = {}, time = GetTime() } end
    elseif command == "AD" then
        local answer = incoming[id]
        if not answer then return end
        for row in rest:gmatch("[^;]+") do
            local index, x, y, name = row:match("^G,(%d+),(%d+),(%d+),(.*)$")
            if index then
                local giver = { x = tonumber(x), y = tonumber(y), name = unescape(name), trivial = true, quests = {} }
                answer.byIndex[index] = giver
                answer.givers[#answer.givers + 1] = giver
            else
                -- Q,<giver>,<quest>,<level>,<flags>,<title>
                local n, quest, level, flags, title = row:match("^Q,(%d+),(%d+),(%-?%d+),(%d+),(.*)$")
                local giver = n and answer.byIndex[n]
                if giver then
                    quest, flags = tonumber(quest), tonumber(flags)
                    if floor(flags / TRIVIAL) % 2 == 0 then giver.trivial = false end
                    ns.questFlags[quest] = flags
                    giver.quests[#giver.quests + 1] =
                        { id = quest, level = tonumber(level), flags = flags, title = unescape(title) }
                end
            end
        end
    elseif command == "AE" then
        local answer = incoming[id]
        if not answer then return end
        incoming[id] = nil
        asked[answer.area] = nil
        -- One asked for before the quests last changed is shown, but asked for again.
        local stale = (sent[id] or answer.time) <= invalidated
        sent[id] = nil
        answers[answer.area] = { time = stale and -MINIMAP_AGE or GetTime(), givers = answer.givers }
        if answer.area == shownArea and world.frame:IsVisible() then drawWorld() end
        if answer.area == homeArea then miniStale = true end
        ns.RefreshWorldIcons()
    elseif command == "ERR" and rest == "busy" and id:match("^path") then
        wipe(asked)
        holdUntil = GetTime() + RETRY
    end
end

-- Quests changed: what was answered no longer holds. Wait for the server to catch up.
local function invalidate()
    for _, answer in pairs(answers) do answer.time = -MINIMAP_AGE end
    invalidated = GetTime()
    holdUntil = GetTime() + 1
    ns.InvalidateDrops()
end

-- Frames -------------------------------------------------------------------------------------

local function mapChanged()
    local area = ns.MapKey()
    if area == shownArea then return end
    shownArea, shownAt = area, GetTime()
    drawWorld()
end

local worldElapsed = 0
world.frame:SetScript("OnUpdate", function(_, delta)
    worldElapsed = worldElapsed + delta
    if worldElapsed < STEP or not shownArea then return end
    worldElapsed = 0
    if db.enabled and DATA[ns.ParentOf(shownArea) or shownArea] and GetTime() - shownAt >= DELAY then ensure(shownArea, MAP_AGE) end
    local frame = world.frame
    if world.itemCount > 0 and (frame:GetEffectiveScale() ~= drawnScale or frame:GetWidth() ~= drawnWidth
        or frame:GetHeight() ~= drawnHeight) then
        drawWorld() -- zoomed or resized: keep the lines' thickness on screen
    end
    drawFloor()
    updateHover()
end)

world.frame:SetScript("OnShow", function(self)
    if not db then return end
    self:RegisterEvent("WORLD_MAP_UPDATE")
    shownArea = nil
    mapChanged()
end)

world.frame:SetScript("OnHide", function(self)
    self:UnregisterEvent("WORLD_MAP_UPDATE")
    tooltip:Hide()
    hoveredKey = nil
    shownArea = nil
end)

world.frame:SetScript("OnEvent", mapChanged)

local miniElapsed = 0
local function updateMini(_, delta)
    miniElapsed = miniElapsed + delta
    if miniElapsed < STEP then return end
    miniElapsed = 0
    local paths = db.enabled and db.minimap
    local spots = (ns.char.rares and ns.char.rareMinimap) or (ns.char.treasures and ns.char.treasureMinimap)
        or db.objectiveMarkers
    local inside = IsInInstance()
    if rehome and not WorldMapFrame:IsShown() then setHome() end
    -- Of the instances, the dungeons have maps; battlegrounds and arenas show nothing.
    if (inside and not (homeArea and ns.IsDungeon(homeArea)))
        or not (paths or db.pins or ns.char.serviceMinimap or spots) then
        clearMini()
        hidePins(1)
        hideServices(1)
        hideSpots()
        return
    end
    -- Notices a change of floor, also where there is nothing to place.
    if inside then playerPosition() end
    if db.pins or DATA[homeArea] then ensure(homeArea, MINIMAP_AGE) end
    drawPins()
    drawServices()
    drawSpots()
    if paths then drawMini() else clearMini() end
    updateHover()
end

local events = CreateFrame("Frame")
events:RegisterEvent("ADDON_LOADED")
events:SetScript("OnEvent", function(self, event, arg1, arg2, _, sender)
    if event == "CHAT_MSG_ADDON" then
        if arg1 == PREFIX and sender == UnitName("player") then receive(arg2) end
    elseif event == "ADDON_LOADED" then
        if arg1 ~= "QuestMap" then return end
        self:UnregisterEvent("ADDON_LOADED")
        QuestMapDB = QuestMapDB or {}
        db = QuestMapDB
        ns.db = db
        if db.pins == nil then db.pins = true end
        if db.repeatable == nil then db.repeatable = true end
        db.mapSize = db.mapSize or 18
        db.minimapSize = db.minimapSize or 14
        if db.enabled == nil then db.enabled = true end
        if db.minimap == nil then db.minimap = true end
        db.trivial = db.trivial or false
        if not db.width or db.width > 10 then db.width = 3 end
        self:RegisterEvent("CHAT_MSG_ADDON")
        self:RegisterEvent("QUEST_ACCEPTED")
        self:RegisterEvent("PLAYER_LEVEL_UP")
        self:RegisterEvent("PLAYER_ENTERING_WORLD")
        self:RegisterEvent("ZONE_CHANGED_NEW_AREA")
        self:RegisterEvent("MINIMAP_UPDATE_ZOOM")
        self:RegisterEvent("ZONE_CHANGED")
        self:RegisterEvent("ZONE_CHANGED_INDOORS")
        -- The map may have been left on another floor.
        WorldMapFrame:HookScript("OnHide", function() rehome = true end)
        hooksecurefunc("GetQuestReward", invalidate)
        hooksecurefunc("AbandonQuest", invalidate)
        mini.frame:SetFrameLevel(Minimap:GetFrameLevel() + 1)
        mini.frame:SetScript("OnUpdate", updateMini)
        ns.HookWorldMap()
        ns.HookServices()
        ns.HookRares()
        ns.HookBosses()
        ns.HookDrops()
        ns.HookTreasures()
        ns.HookObjectives()
        ns.BuildOptions()
    elseif event == "PLAYER_ENTERING_WORLD" or event == "ZONE_CHANGED_NEW_AREA" then
        rehome = true
        nextLocate, locateWait = 0, 0
        lastPlace.x = nil
        updateIndoors()
    elseif event == "MINIMAP_UPDATE_ZOOM" then
        updateIndoors()
    elseif event == "ZONE_CHANGED" or event == "ZONE_CHANGED_INDOORS" then
        rehome = true -- a floor can change without the zone changing
    else
        invalidate()
    end
end)

-- /qm ----------------------------------------------------------------------------------------

local function say(text)
    DEFAULT_CHAT_FRAME:AddMessage("|cffffd100QuestMap:|r " .. text)
end

SLASH_QUESTMAP1 = "/qm"
SLASH_QUESTMAP2 = "/questmap"
SlashCmdList.QUESTMAP = function(input)
    if input:lower():match("^%s*status") then
        local count = 0
        for _ in pairs(answers) do count = count + 1 end
        say(("%d requests sent, %d maps answered. Paths drawn: world map %d, minimap %d. Minimap icons: %d. Your map: %s.")
            :format(requests, count, world.itemCount, mini.itemCount, pinsUsed, tostring(homeArea)))
    elseif input:lower():match("^%s*targets") then
        ns.PrintTargets(say)
    else
        ns.OpenOptions()
    end
end
