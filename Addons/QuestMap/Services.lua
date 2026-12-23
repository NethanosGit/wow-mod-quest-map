-- Service icons: on the world map, DragonUI's flight point, inn and graveyard pins restyled and
-- pins of our own for trainers, vendors, mailboxes and the like (Places.lua). The minimap's pins
-- are drawn by QuestMap.lua from the same list.

local _, ns = ...

local DATA = QuestMapPlaces or {}    -- map key -> { { category, x, y, side, name, title }, ... }
local FLOORS = QuestMapFloors or {}  -- area -> floor -> bounds, for maps with a map per floor
local CACHE_AGE = 2                  -- DragonUI's own filters can change what's shown
local OWN = "Interface\\AddOns\\QuestMap\\textures\\poi\\"
local TRACKING = "Interface\\Minimap\\Tracking\\"
local CLASS = "Interface\\AddOns\\QuestMap\\textures\\classes\\"
local HOME_SCALE = 1.3               -- DragonUI's hearthstone inn stays bigger than the rest
local NUDGE_GAP, NUDGE_PASSES = 0.9, 8
-- Trainers of one class closer together than this many icon sizes share an icon.
local GROUP_REACH = 2
local NO_ICON = "Interface\\Icons\\INV_Misc_QuestionMark"

-- In the settings' order. "dragonui" names the DragonUI setting of a pin it draws itself, and
-- "data" its table of them.
-- "icon" is a texture, one per side, or (for trade goods) an item whose icon is used.
local CATEGORIES = {
    { key = "flight",         label = "Flight masters",    dragonui = "flightPoints", data = "FlightPoints",
      icon = { A = OWN .. "travelA", H = OWN .. "travelH", N = OWN .. "travelL" } },
    { key = "inn",            label = "Innkeepers",        dragonui = "inns",       data = "Inns",       icon = OWN .. "Innkeeper" },
    { key = "graveyard",      label = "Graveyards",        dragonui = "graveyards", data = "Graveyards", icon = OWN .. "Raid-Icon-Rez" },
    { key = "stable",         label = "Stable masters",
      icon = { A = OWN .. "StablemasterA", H = OWN .. "StablemasterH", N = OWN .. "StablemasterN" } },
    { key = "repair",         label = "Repair",            icon = TRACKING .. "Repair" },
    { key = "mailbox",        label = "Mailboxes",         icon = TRACKING .. "Mailbox" },
    { key = "auction",        label = "Auctioneers",       icon = TRACKING .. "Auctioneer", merge = true },
    { key = "banker",         label = "Bankers",           icon = OWN .. "BankNew", merge = true },
    -- "optional": listed only on a server that has one (mod-transmog).
    { key = "transmog",       label = "Transmogrifiers",   icon = OWN .. "Transmogger", optional = true },
    { key = "battlemaster",   label = "Battlemasters",     icon = TRACKING .. "BattleMaster" },
    { key = "weapon",         label = "Weapon masters",    icon = OWN .. "weaponmaster" },
    { key = "barber",         label = "Barbers",           icon = OWN .. "barbershop" },
    { key = "portal",         label = "Portal trainers",   icon = OWN .. "Vehicle-AllianceMagePortal" },
    { key = "reagents",       label = "Reagent vendors",   icon = TRACKING .. "Reagents" },
    { key = "poisons",        label = "Poison vendors",    icon = TRACKING .. "Poisons" },
    { key = "ammo",           label = "Ammo vendors",      icon = TRACKING .. "Ammunition" },
    { key = "trade",          label = "Trade goods",       item = 2321 },
    { key = "prof_alchemy",        label = "Alchemy",        icon = OWN .. "Alchemy" },
    { key = "prof_blacksmithing",  label = "Blacksmithing",  icon = OWN .. "Blacksmithing" },
    { key = "prof_cooking",        label = "Cooking",        icon = OWN .. "Cooking" },
    { key = "prof_enchanting",     label = "Enchanting",     icon = OWN .. "Enchanting" },
    { key = "prof_engineering",    label = "Engineering",    icon = OWN .. "Engineering" },
    { key = "prof_firstaid",       label = "First Aid",      icon = OWN .. "green_plus" },
    { key = "prof_fishing",        label = "Fishing",        icon = OWN .. "Fishing" },
    { key = "prof_herbalism",      label = "Herbalism",      icon = OWN .. "Herbalism" },
    { key = "prof_inscription",    label = "Inscription",    icon = OWN .. "Inscription" },
    { key = "prof_jewelcrafting",  label = "Jewelcrafting",  icon = OWN .. "Jewelcrafting" },
    { key = "prof_leatherworking", label = "Leatherworking", icon = OWN .. "Leatherworking" },
    { key = "prof_mining",         label = "Mining",         icon = OWN .. "Mining" },
    { key = "prof_skinning",       label = "Skinning",       icon = OWN .. "Skinning" },
    { key = "prof_tailoring",      label = "Tailoring",      icon = OWN .. "Tailoring" },
    -- Class trainers: icons cut from JiberishIcons (tools/make_class_icons.py).
    { key = "class_warrior",       label = "Warrior",      icon = CLASS .. "warrior" },
    { key = "class_paladin",       label = "Paladin",      icon = CLASS .. "paladin" },
    { key = "class_hunter",        label = "Hunter",       icon = CLASS .. "hunter" },
    { key = "class_rogue",         label = "Rogue",        icon = CLASS .. "rogue" },
    { key = "class_priest",        label = "Priest",       icon = CLASS .. "priest" },
    { key = "class_deathknight",   label = "Death Knight", icon = CLASS .. "deathknight" },
    { key = "class_shaman",        label = "Shaman",       icon = CLASS .. "shaman" },
    { key = "class_mage",          label = "Mage",         icon = CLASS .. "mage" },
    { key = "class_warlock",       label = "Warlock",      icon = CLASS .. "warlock" },
    { key = "class_druid",         label = "Druid",        icon = CLASS .. "druid" },
}
-- Leave out the optional ones Places.lua has none of.
local present = {}
for _, places in pairs(DATA) do
    for _, place in ipairs(places) do present[place[1]] = true end
end
for i = #CATEGORIES, 1, -1 do
    if CATEGORIES[i].optional and not present[CATEGORIES[i].key] then table.remove(CATEGORIES, i) end
end
ns.SERVICES = CATEGORIES
-- The settings pages and the world map's filter menu list the categories under these.
ns.GROUPS = { "Town", "Professions", "Classes" }
for _, category in ipairs(CATEGORIES) do
    category.group = category.key:find("^prof_") and "Professions"
        or category.key:find("^class_") and "Classes" or "Town"
end

local byKey = {}
for _, category in ipairs(CATEGORIES) do byKey[category.key] = category end

local function dragonMap()
    return DragonUI and DragonUI.WorldMap
end

local function iconFor(category, side)
    if category.item then return GetItemIcon(category.item) end
    local icon = category.icon
    if type(icon) == "table" then return icon[side] or icon.N end
    return icon
end

-- A category's icon in the settings pages and menus.
function ns.ServiceIcon(category)
    return iconFor(category, "N") or NO_ICON
end

-- Each character ticks its own; everything starts off.
function ns.ServiceShown(category)
    return ns.char.services[category.key] == true
end

-- DragonUI keeps its pin settings in a profile characters can share, so the character's own
-- choice is written there whenever it plays.
local function applyToDragonUI()
    local map = dragonMap()
    if not (map and map.Config) then return end
    local config, changed = map:Config(), false
    for _, category in ipairs(CATEGORIES) do
        if category.dragonui then
            local shown = ns.ServiceShown(category)
            if (config[category.dragonui] ~= false) ~= shown then
                config[category.dragonui] = shown
                changed = true
            end
        end
    end
    if changed and WorldMapFrame:IsShown() then map.RefreshMapPins() end
end

local dirty = true
local cache = {}                     -- map key -> { time, places to show }

function ns.SetServiceShown(category, shown)
    ns.char.services[category.key] = shown
    dirty = true
    wipe(cache)
    if category.dragonui then applyToDragonUI() end
end

function ns.SetGroupShown(group, shown)
    for _, category in ipairs(CATEGORIES) do
        if category.group == group then ns.SetServiceShown(category, shown) end
    end
end

-- The key a map is listed under: its area, or area * 1000 + floor for one of its floors.
function ns.PlaceKey(area, level)
    return level > 0 and area * 1000 + level or area
end

-- The bounds of a floor, for a map that has them.
function ns.FloorMap(area, level)
    return FLOORS[area] and FLOORS[area][level]
end

-- The places on a map this character wants to see, as { place = ..., category = ... }.
function ns.PlacesShown(key)
    local entry = cache[key]
    if entry and GetTime() - entry.time < CACHE_AGE then return entry.list end
    local list = {}
    local side = UnitFactionGroup("player") == "Horde" and "H" or "A"
    for _, place in ipairs(DATA[key] or {}) do
        local category = byKey[place[1]]
        if category and (place[4] == "N" or place[4] == side) and ns.ServiceShown(category) then
            list[#list + 1] = { place = place, category = category }
        end
    end
    cache[key] = { time = GetTime(), list = list }
    return list
end

function ns.PlaceIcon(item)
    return iconFor(item.category, item.place[4])
end

-- Dungeon and raid entrances -----------------------------------------------------------------

-- Entrances at one spot (an instance's wings) share an icon.
local ENTRANCES = {
    dungeon = { label = "Dungeon", icon = ns.DUNGEON_ICON, merge = true },
    raid = { label = "Raid", icon = ns.RAID_ICON, merge = true },
}
local NONE = {}
local entranceCache = {}             -- map name -> its entrances as { place, category }

-- The entrances on a map, for the minimap, from DragonUI's list and its "Show Dungeon Entrances"
-- filter. (On the world map DragonUI draws them itself.)
function ns.Entrances(mapName)
    local map = dragonMap()
    if not (map and map.Entrances and mapName) or map:Config().entrances == false then return NONE end
    local list = entranceCache[mapName]
    if not list then
        list = {}
        for _, entry in ipairs(map.Entrances[mapName] or {}) do
            local category = ENTRANCES[entry.raid and "raid" or "dungeon"]
            local name = (entry.lfg and GetLFGDungeonInfo(entry.lfg)) or entry.name
            local kind = entry.raid and RAID or LFG_TYPE_DUNGEON
            local levels = map.DungeonLevelText and map.DungeonLevelText(entry.lfg, entry.raid)
            local place = { "entrance", entry.x * 10000, entry.y * 10000, "N", name,
                levels and (kind .. " " .. levels) or kind }
            list[#list + 1] = { place = place, category = category }
        end
        entranceCache[mapName] = list
    end
    return list
end

-- Which of the two an entrance pin of DragonUI's is, told by the start of its second line.
local function entranceKind(text)
    if not text then return end
    if text:find(RAID, 1, true) == 1 then return "raid" end
    if text:find(LFG_TYPE_DUNGEON, 1, true) == 1 then return "dungeon" end
end

-- DragonUI's pins ----------------------------------------------------------------------------

-- The side of a flight point pin, found by its name among the ones DragonUI has for this map.
local function flightSide(map, name)
    local points = map.FlightPoints and map.FlightPoints[GetMapInfo() or ""]
    local names = map.FlightPointName
    names = names and (names[GetLocale()] or (GetLocale() == "esMX" and names.esES))
    for _, point in ipairs(points or {}) do
        if ((names and names[point.name]) or point.name) == name then
            return point.faction == "Alliance" and "A" or point.faction == "Horde" and "H" or "N"
        end
    end
    return "N"
end

local dragonPins, children = {}, 0

local function findPins(...)
    wipe(dragonPins)
    for i = 1, select("#", ...) do
        local child = select(i, ...)
        if child.icon and child.glow and child.count then dragonPins[#dragonPins + 1] = child end
    end
end

local function restyleDragonPins()
    local map = dragonMap()
    if not map then return end
    local count = WorldMapButton:GetNumChildren()
    if count ~= children then
        children = count
        findPins(WorldMapButton:GetChildren())
    end
    local L = DragonUI.L
    for _, pin in ipairs(dragonPins) do
        if pin:IsShown() and not (pin.quests or pin.givers) then
            local key
            local entrance = entranceKind(pin.kind)
            if entrance then
                key = entrance
            elseif pin.kind == L["Flight Master"] then
                key = "flight"
            elseif pin.kind == MINIMAP_TRACKING_INNKEEPER then
                key = "inn"
            elseif not pin.kind and pin.name == L["Graveyard"] then
                key = "graveyard"
            end
            if key then
                -- DragonUI puts a note on the hearthstone's inn only.
                local size = ns.db.mapSize * (pin.note and HOME_SCALE or 1)
                local current = pin.icon:GetTexture()
                if not (current and current:lower():find("addons\\questmap\\", 1, true))
                    or math.abs(pin:GetWidth() - size) > 0.1 then
                    pin.icon:SetTexture(iconFor(byKey[key] or ENTRANCES[key],
                        key == "flight" and flightSide(map, pin.name)))
                    pin.icon:SetTexCoord(0, 1, 0, 1)
                    pin:SetSize(size, size)
                end
            end
        end
    end
end

-- Our pins -----------------------------------------------------------------------------------

local pool, used = {}, 0
local drawn = {}                     -- what the pins were last drawn for

local function pinEnter(self)
    -- The minimap sits at the screen's edge, so its tooltips open leftwards.
    GameTooltip:SetOwner(self, self:GetParent() == Minimap and "ANCHOR_LEFT" or "ANCHOR_RIGHT")
    GameTooltip:SetText(self.place[5], 1, 1, 1)
    local title = self.place[6]
    GameTooltip:AddLine(title ~= "" and title or self.label, 0.8, 0.8, 0.8)
    -- The others sharing this icon.
    for i = 2, self.places and #self.places or 0 do
        local other = self.places[i]
        GameTooltip:AddLine(other[5], 1, 1, 1)
        GameTooltip:AddLine(other[6] ~= "" and other[6] or self.label, 0.8, 0.8, 0.8)
    end
    GameTooltip:Show()
end

local function pinLeave()
    GameTooltip:Hide()
end

-- A service pin, for the world map or the minimap.
function ns.NewServicePin(parent)
    -- Plain frames on the minimap, so add-ons that gather its buttons leave them alone.
    local pin = CreateFrame(parent == Minimap and "Frame" or "Button", nil, parent)
    pin:EnableMouse(true)
    pin.texture = pin:CreateTexture(nil, "OVERLAY")
    pin.texture:SetAllPoints(pin)
    pin:SetScript("OnEnter", pinEnter)
    pin:SetScript("OnLeave", pinLeave)
    return pin
end

local function acquire(index)
    local pin = pool[index]
    if not pin then
        pin = ns.NewServicePin(WorldMapButton)
        pool[index] = pin
    end
    return pin
end

-- Pins that would cover each other slide apart.
local function spread(items, size, width, height)
    local minDist = size * NUDGE_GAP
    for _ = 1, NUDGE_PASSES do
        local moved = false
        for i = 1, #items - 1 do
            local a = items[i]
            for j = i + 1, #items do
                local b = items[j]
                local dx, dy = b.px - a.px, b.py - a.py
                if dx < minDist and dx > -minDist and dy < minDist and dy > -minDist then
                    local dist = math.sqrt(dx * dx + dy * dy)
                    if dist < minDist then
                        if dist < 0.5 then
                            local angle = (i + j) * 2.399
                            dx, dy, dist = math.cos(angle), math.sin(angle), 1
                        end
                        local push = (minDist - dist) / dist * 0.5
                        a.px, a.py = a.px - dx * push, a.py - dy * push
                        b.px, b.py = b.px + dx * push, b.py + dy * push
                        moved = true
                    end
                end
            end
        end
        if not moved then break end
    end
    for _, item in ipairs(items) do
        item.px = math.max(size / 2, math.min(width - size / 2, item.px))
        item.py = math.max(size / 2, math.min(height - size / 2, item.py))
    end
end

ns.Spread = spread

-- Merges the items of one category that are close together, for class trainers and for the
-- categories marked "merge". Every other item is left alone.
-- Items are { px, py, place, category }, in the units size is in; a merged one sits at the middle
-- of its trainers and lists them in places.
function ns.GroupTrainers(items, size)
    local reach = size * GROUP_REACH
    local result, groups = {}, {}
    for _, item in ipairs(items) do
        local category = item.category
        if category.group ~= "Classes" and not category.merge then
            result[#result + 1] = item
        else
            local home
            for _, group in ipairs(groups) do
                local dx, dy = group.px - item.px, group.py - item.py
                if group.category == category and dx * dx + dy * dy < reach * reach then
                    home = group
                    break
                end
            end
            if home then
                local n = #home.places
                home.px, home.py = (home.px * n + item.px) / (n + 1), (home.py * n + item.py) / (n + 1)
                home.places[n + 1] = item.place
            else
                item.places = { item.place }
                groups[#groups + 1] = item
                result[#result + 1] = item
            end
        end
    end
    return result
end

-- Whether DragonUI has its own pins of a category for the map on screen.
local function dragonDraws(category, area, level)
    local map = dragonMap()
    if not (category.dragonui and map) then return false end
    -- Its data covers every zone, but only some floors (keyed Dalaran1 and so on) and none of the
    -- starting zones' own maps.
    if level == 0 and not ns.ParentOf(area) then return true end
    local points = map[category.data]
    return points and points[(GetMapInfo() or "") .. (level > 0 and level or "")] and true or false
end

local function draw(area, level, scale)
    local items = {}
    local width, height = WorldMapButton:GetWidth() * scale, WorldMapButton:GetHeight() * scale
    -- A map without floors of its own is only listed for its terrain view.
    if ns.FloorMap(area, level) or level == 0 then
        for _, shown in ipairs(ns.PlacesShown(ns.PlaceKey(area, level))) do
            if not dragonDraws(shown.category, area, level) then
                local place = shown.place
                items[#items + 1] = { px = place[2] / 10000 * width, py = place[3] / 10000 * height,
                    place = place, category = shown.category }
            end
        end
    end
    local size = ns.db.mapSize
    items = ns.GroupTrainers(items, size)
    spread(items, size, width, height)
    for index, item in ipairs(items) do
        local pin = acquire(index)
        pin.place, pin.places, pin.label = item.place, item.places, item.category.label
        pin.texture:SetTexture(ns.PlaceIcon(item))
        pin:SetScale(1 / scale)
        pin:SetSize(size, size)
        -- Below DragonUI's pins, so quest givers stay on top.
        pin:SetFrameLevel(WorldMapButton:GetFrameLevel() + 1)
        pin:ClearAllPoints()
        pin:SetPoint("CENTER", WorldMapButton, "TOPLEFT", item.px, -item.py)
        pin:Show()
    end
    for index = #items + 1, used do pool[index]:Hide() end
    used = #items
end

local function update()
    local map = dragonMap()
    local scale = map and map.canvasScale or 1
    local _, area, level = ns.MapKey()
    local size, width = ns.db.mapSize, WorldMapButton:GetWidth()
    if dirty or area ~= drawn.area or level ~= drawn.level or size ~= drawn.size or scale ~= drawn.scale
        or width ~= drawn.width then
        dirty = false
        drawn.area, drawn.level, drawn.size, drawn.scale, drawn.width = area, level, size, scale, width
        draw(area, level, scale)
    end
    restyleDragonPins()
end

-- DragonUI's filter menu ---------------------------------------------------------------------

local function groupEntries(group)
    local entries = {
        { text = "Show all", keepShown = true, func = function() ns.SetGroupShown(group, true) end },
        { text = "Hide all", keepShown = true, func = function() ns.SetGroupShown(group, false) end },
        { isDivider = true },
    }
    for _, category in ipairs(CATEGORIES) do
        if category.group == group then
            entries[#entries + 1] = {
                text = category.label,
                icon = ns.ServiceIcon(category),
                checked = function() return ns.ServiceShown(category) end,
                keepShown = true,
                func = function() ns.SetServiceShown(category, not ns.ServiceShown(category)) end,
            }
        end
    end
    return entries
end

-- DragonUI's own filters, with its three service toggles moved into the groups below them.
local function filterEntries(own)
    local moved = {}
    for _, text in ipairs({ "Show Flight Points", "Show Inns", "Show Graveyards" }) do
        moved[DragonUI.L[text]] = true
    end
    local entries = {}
    for _, entry in ipairs(own) do
        if not moved[entry.text] then entries[#entries + 1] = entry end
    end
    entries[#entries + 1] = ns.DropsMenuEntry()
    entries[#entries + 1] = ns.RaresMenuEntry()
    entries[#entries + 1] = ns.TreasuresMenuEntry()
    entries[#entries + 1] = ns.BossesMenuEntry()
    entries[#entries + 1] = { isDivider = true }
    entries[#entries + 1] = { text = "Map Icons", isTitle = true }
    for _, group in ipairs(ns.GROUPS) do
        entries[#entries + 1] = { text = group, menu = function() return groupEntries(group) end }
    end
    entries[#entries + 1] = {
        text = "Map Icons on Minimap",
        checked = function() return ns.char.serviceMinimap end,
        keepShown = true,
        func = function() ns.char.serviceMinimap = not ns.char.serviceMinimap end,
    }
    return entries
end

local function hookFilterMenu()
    local menu = DragonUI and DragonUI.Menu
    if not menu then return end
    local open = menu.Open
    menu.Open = function(anchor, entries, ...)
        if anchor and anchor == DragonUIWorldMapFilterButton then entries = filterEntries(entries) end
        return open(anchor, entries, ...)
    end
end

function ns.HookServices()
    QuestMapCharDB = QuestMapCharDB or {}
    ns.char = QuestMapCharDB
    ns.char.services = ns.char.services or {}
    if ns.char.serviceMinimap == nil then ns.char.serviceMinimap = true end
    -- These were account wide before.
    ns.db.services, ns.db.serviceMinimap = nil, nil

    CreateFrame("Frame", nil, WorldMapButton):SetScript("OnUpdate", update)
    hookFilterMenu()
    WorldMapFrame:HookScript("OnShow", applyToDragonUI)
    local events = CreateFrame("Frame")
    events:RegisterEvent("PLAYER_ENTERING_WORLD")
    events:SetScript("OnEvent", applyToDragonUI)
end
