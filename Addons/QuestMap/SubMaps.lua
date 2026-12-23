-- The maps the client's own files lack: the starting zones and caves of Trimitor's WDM patch, which
-- Project Reforged includes, and the dungeons (Maps.lua). The server answers for them as for any
-- other. What the add-on's own data holds is listed for the zone map a starting zone or cave is
-- part of, and is moved onto the map here the first time it is asked for.

local _, ns = ...

local SUBS = QuestMapSubMaps or {}         -- area -> { map, left, right, top, bottom, parent, cave }
local GROUND = QuestMapSubMapGround or {}  -- area -> row -> { first column, last column, ... }
local DUNGEONS = QuestMapDungeons or {}    -- area -> floor -> bounds
local AREAS = QuestMapAreas
local CENTER, CHUNK = 1600 / 3 * 32, 100 / 3 -- yards

local floor = math.floor

for area, bounds in pairs(SUBS) do AREAS[area] = bounds end
for area, floors in pairs(DUNGEONS) do
    for level, bounds in pairs(floors) do
        if level == 0 then
            AREAS[area] = bounds
        else
            QuestMapFloors[area] = QuestMapFloors[area] or {}
            QuestMapFloors[area][level] = bounds
        end
    end
end

-- The key of the map on screen, or of the one selected while it's closed: its area, or a floor of it.
function ns.MapKey()
    local area, level = (GetCurrentMapAreaID() or 0) - 1, GetCurrentMapDungeonLevel() or 0
    -- Where the first map is the terrain, the floors come after it.
    if level > 0 and DungeonUsesTerrainMap() then level = level - 1 end
    return ns.PlaceKey(area, level), area, level
end

-- Whether a map key is of a dungeon.
function ns.IsDungeon(key)
    return DUNGEONS[key] ~= nil or (key >= 1000 and DUNGEONS[floor(key / 1000)] ~= nil)
end

-- Whether a map key is of one of several floors of a dungeon.
function ns.HasFloors(key)
    local floors = DUNGEONS[floor(key / 1000)]
    return floors and next(floors, (next(floors))) ~= nil
end

-- The zone map a starting zone's map is part of, or nil for any other map.
function ns.ParentOf(area)
    local sub = SUBS[area]
    return sub and not sub.cave and sub.parent or nil
end

-- A place on one map, from 0 to `unit` across, as the same place on another.
local function move(x, y, from, to, unit)
    local east = from[2] + x / unit * (from[3] - from[2])
    local south = from[4] + y / unit * (from[5] - from[4])
    return (east - to[2]) / (to[3] - to[2]) * unit, (south - to[4]) / (to[5] - to[4]) * unit
end

local function round(value) return floor(value + 0.5) end

-- A place on a starting zone's map, in 1/10000 of it, on its zone's map.
function ns.ToParent(area, x, y)
    local px, py = move(x, y, SUBS[area], AREAS[SUBS[area].parent], 10000)
    return round(px), round(py)
end

-- A place on the zone's map (from 0 to `unit` across) on the map of a starting zone in it, or nil
-- when it isn't in there.
function ns.FromParent(area, x, y, unit)
    local bounds = SUBS[area]
    local cx, cy = move(x, y, AREAS[bounds.parent], bounds, unit)
    if cx < 0 or cx > unit or cy < 0 or cy > unit then return end
    local ground = GROUND[area]
    if ground then
        local west = bounds[2] + cx / unit * (bounds[3] - bounds[2])
        local north = bounds[4] + cy / unit * (bounds[5] - bounds[4])
        local row, column = ground[floor((CENTER - north) / CHUNK)], floor((CENTER - west) / CHUNK)
        local inside = false
        for i = 1, row and #row or 0, 2 do
            if column >= row[i] and column <= row[i + 1] then inside = true end
        end
        if not inside then return end
    end
    return cx, cy
end

-- A path of the zone's map on a map in it. Parts of it may be off the map: drawing clips them.
local routes = {}
function ns.RouteFromParent(area, route)
    local known = routes[area]
    if not known then
        known = {}
        routes[area] = known
    end
    if not known[route] then
        local from, to = AREAS[SUBS[area].parent], SUBS[area]
        known[route] = route:gsub("(%-?%d+),(%-?%d+)", function(x, y)
            x, y = move(x, y, from, to, 10000)
            return round(x) .. "," .. round(y)
        end)
    end
    return known[route]
end

-- Fills in a data table's rows for a map from those of the zone it is part of, when first asked for.
-- take(area, row) gives the row for the map, or nil.
local function derive(data, caves, take)
    if not data then return end
    setmetatable(data, { __index = function(self, area)
        local sub = SUBS[area]
        local rows = sub and sub.parent and (caves or not sub.cave) and rawget(self, sub.parent)
        if not rows then return end
        local list = {}
        for _, row in ipairs(rows) do list[#list + 1] = take(area, row) end
        rawset(self, area, list)
        return list
    end })
end

-- { category, x, y, side, name, title }
derive(QuestMapPlaces, false, function(area, row)
    local x, y = ns.FromParent(area, row[2], row[3], 10000)
    return x and { row[1], x, y, row[4], row[5], row[6] }
end)

-- { quest, item, x, y, sources, path, ... }
derive(QuestMapDrops, false, function(area, row)
    local x, y = ns.FromParent(area, row[3], row[4], 10000)
    if not x then return end
    local copy = { row[1], row[2], x, y, row[5] }
    for i = 6, #row do copy[i] = ns.RouteFromParent(area, row[i]) end
    return copy
end)

-- { entry, x, y, path, ... }. All within the map's edges: the server says which are really there.
derive(QuestMapRares, true, function(area, row)
    local x, y = move(row[2], row[3], AREAS[SUBS[area].parent], SUBS[area], 10000)
    if x < 0 or x > 10000 or y < 0 or y > 10000 then return end
    local copy = { row[1], x, y }
    for i = 4, #row do copy[i] = ns.RouteFromParent(area, row[i]) end
    return copy
end)

-- The server ----------------------------------------------------------------------------------

local OFF_FOR = 60                 -- seconds without requests once the module turns out to be off
local offUntil = 0

-- Whether the server's module is off or missing, as far as is known.
function ns.ServerOff() return GetTime() < offUntil end

-- Reads a message for signs of that: "OFF", or a request of the add-on's own handed back.
function ns.WatchServer(message)
    if message:find("^OFF:") or message:find("^[AITRO]:") then offUntil = GetTime() + OFF_FOR end
end
