-- Treasure chests on the world map: the ones that are up now, as the server module mod-quest-map
-- lists them. Chests close together share one icon in the middle of them, and while it is hovered
-- (or always, as set) a gold outline goes around them. QuestMap.lua draws the outlines with the
-- paths of moving quest givers, and puts each chest on the minimap.
--
-- The groups and outlines are worked out only when the server's list changes, and the pins placed
-- only when the map shown does.

local _, ns = ...

local PREFIX = "QMP"
local ICON = "Interface\\AddOns\\QuestMap\\textures\\treasures\\chest"
local NAME = "Treasure chests"
local MAP_W, MAP_H = 1002, 668     -- WorldMapDetailFrame, in its own units
local CLUSTER = 45                 -- chests closer than this share an icon (map units)
local PAD = 12                     -- the outline's distance from its chests
local STEPS = 12                   -- corners of the circle rounding the outline at each chest
local DELAY = 0.2                  -- before asking, so flipping through maps asks once
local TIMEOUT = 5                  -- an unanswered request may be repeated after this
local RETRY = 1.5                  -- after "busy"
local MAP_AGE = 30                 -- seconds an answer serves the world map
local OPEN_AGE = 5                 -- ... and on opening the map
local MINIMAP_AGE = 60             -- ... and the minimap, before asking again
local FADE = 0.25                  -- seconds an outline takes to fade in or out on hover
local STEP = 0.05                  -- seconds between checks of what the map shows

local abs, floor, min, max = math.abs, math.floor, math.min, math.max
local format, concat, sort, tonumber, GetTime = string.format, table.concat, table.sort, tonumber, GetTime

local answers = {}                 -- area -> { time, signature, groups }
local incoming = {}                -- request id -> the answer being received
local asked = {}                   -- area -> when a request for it counts as lost
local holdUntil, requests = 0, 0
local pool, used = {}, 0
local shown = {}                   -- the groups drawn on the map on screen
local drawnArea, drawnSize, drawnScale, drawnWidth
local dirty = true
local shownArea, shownAt
local hovered                      -- the group of the pin under the cursor
local fading = false               -- some outline is still on its way in or out
local elapsedSince = 0

local circle = {}
for i = 0, STEPS - 1 do
    local angle = i * 2 * math.pi / STEPS
    circle[#circle + 1] = { PAD * math.cos(angle), PAD * math.sin(angle) }
end

-- Settings -----------------------------------------------------------------------------------

function ns.SetTreasuresShown(value)
    ns.char.treasures = value
    dirty = true
end

function ns.TreasuresMenuEntry()
    return {
        text = "Show Treasure Chests",
        checked = function() return ns.char.treasures end,
        keepShown = true,
        func = function() ns.SetTreasuresShown(not ns.char.treasures) end,
    }
end

-- Groups and outlines ------------------------------------------------------------------------

local function before(a, b)
    return a[1] < b[1] or (a[1] == b[1] and a[2] < b[2])
end

-- Adds to `out` the half of the convex hull met walking the sorted points from `from` to `to`
-- (Andrew's monotone chain), without its last point.
local function chain(out, points, from, to, step)
    local base = #out
    for i = from, to, step do
        local p = points[i]
        local n = #out
        while n >= base + 2 do
            local a, b = out[n - 1], out[n]
            if (b[1] - a[1]) * (p[2] - a[2]) - (b[2] - a[2]) * (p[1] - a[1]) > 0 then break end
            out[n] = nil
            n = n - 1
        end
        out[n + 1] = p
    end
    out[#out] = nil
end

-- A closed path around the chests, as "x,y,x,y,..." in 1/10000 of the map.
local function outline(chests)
    local points, n = {}, 0
    for _, chest in ipairs(chests) do
        for i = 1, STEPS do
            n = n + 1
            points[n] = { chest.mx + circle[i][1], chest.my + circle[i][2] }
        end
    end
    sort(points, before)

    local hull = {}
    chain(hull, points, 1, n, 1)
    chain(hull, points, n, 1, -1)

    local ring = {}
    for i = 1, #hull + 1 do
        local p = hull[i] or hull[1]
        ring[i] = format("%d,%d", floor(min(max(p[1] / MAP_W, 0), 1) * 10000 + 0.5),
            floor(min(max(p[2] / MAP_H, 0), 1) * 10000 + 0.5))
    end
    return concat(ring, ",")
end

-- The chests in groups, each chest within CLUSTER of another of its group.
local function group(chests)
    local groups, count = {}, #chests
    -- Sorted from left to right, so a chest's neighbours are found without trying every other.
    sort(chests, function(a, b) return a.mx < b.mx or (a.mx == b.mx and a.my < b.my) end)
    local parent = {}
    for i = 1, count do parent[i] = i end
    local function root(i)
        while parent[i] ~= i do
            parent[i] = parent[parent[i]]
            i = parent[i]
        end
        return i
    end
    for i = 1, count do
        local a = chests[i]
        for j = i + 1, count do
            local b = chests[j]
            local dx = b.mx - a.mx
            if dx >= CLUSTER then break end
            local dy = b.my - a.my
            if abs(dy) < CLUSTER and dx * dx + dy * dy < CLUSTER * CLUSTER then
                parent[root(j)] = root(i)
            end
        end
    end

    local byRoot = {}
    for i = 1, count do
        local r = root(i)
        local found = byRoot[r]
        if not found then
            found = { chests = {}, opacity = 0 }
            byRoot[r] = found
            groups[#groups + 1] = found
        end
        found.chests[#found.chests + 1] = chests[i]
    end

    for _, found in ipairs(groups) do
        local x, y = 0, 0
        for _, chest in ipairs(found.chests) do x, y = x + chest.mx, y + chest.my end
        found.x, found.y = x / #found.chests / MAP_W, y / #found.chests / MAP_H
        if #found.chests > 1 then found.route = outline(found.chests) end
    end
    return groups
end

-- Server -------------------------------------------------------------------------------------

local function unescape(text)
    return (text:gsub("%%(%x%x)", function(hex) return string.char(tonumber(hex, 16)) end))
end

-- Answers older than `age` seconds are asked for again.
local function expire(age)
    local limit = GetTime() - age
    for _, answer in pairs(answers) do
        if answer.time <= limit then answer.time = -MAP_AGE end
    end
end

-- Takes a finished answer. The same chests as before leave the map as it is.
local function accept(answer)
    local old = answers[answer.area]
    sort(answer.rows)
    local signature = concat(answer.rows, ";")
    if old and old.signature == signature then
        old.time = GetTime()
        return
    end

    local groups = group(answer.chests)
    if old then
        -- An outline that stays keeps its fade; the drawing of one that's gone is dropped.
        local kept = {}
        for _, found in ipairs(groups) do
            if found.route then kept[found.route] = found end
        end
        for _, found in ipairs(old.groups) do
            if found.route then
                if kept[found.route] then
                    kept[found.route].opacity = found.opacity
                else
                    ns.ForgetPath(found.route)
                end
            end
        end
    end
    answers[answer.area] = { time = GetTime(), signature = signature, groups = groups,
        chests = answer.chests }
    dirty = true
end

-- Only rogues have Lockpicking: for the rest, a chest it alone opens is left out. One that a key
-- opens too stays.
local function openable(kind)
    if kind.skill == 0 or kind.key then return true end
    local _, class = UnitClass("player")
    return class == "ROGUE"
end

local function receive(message)
    local command, id, rest = message:match("^(%u+):([^:]*):?(.*)$")
    if command == "TR" then
        local area = tonumber(rest:match("^(%d+)"))
        if area then incoming[id] = { area = area, kinds = {}, chests = {}, rows = {} } end
    elseif command == "TD" then
        local answer = incoming[id]
        if not answer then return end
        for row in rest:gmatch("[^;]+") do
            local entry, x, y = row:match("^C,(%d+),(%d+),(%d+)$")
            if entry then
                local kind = answer.kinds[entry]
                if kind and openable(kind) then
                    answer.rows[#answer.rows + 1] = row
                    answer.chests[#answer.chests + 1] =
                        { kind = kind, mx = x / 10000 * MAP_W, my = y / 10000 * MAP_H }
                end
            else
                local skill, key, name
                entry, skill, key, name = row:match("^N,(%d+),(%d+),([^,]*),(.*)$")
                if entry then
                    answer.kinds[entry] = { name = unescape(name), skill = tonumber(skill),
                        key = key ~= "-" and unescape(key) or nil }
                end
            end
        end
    elseif command == "TE" then
        local answer = incoming[id]
        if not answer then return end
        incoming[id] = nil
        asked[answer.area] = nil
        accept(answer)
    elseif command == "TG" then -- a chest near you is gone
        expire(0)
        holdUntil = GetTime() + 1 -- let the server finish removing it
    elseif command == "ERR" and rest == "busy" and id:match("^chest") then
        wipe(asked)
        holdUntil = GetTime() + RETRY
    end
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
    SendAddonMessage(PREFIX, "T:chest" .. requests .. ":" .. area, "WHISPER", UnitName("player"))
end

-- Outlines -----------------------------------------------------------------------------------

-- Calls add(name, path, opacity) for each outline to show on the area: that of the hovered icon
-- and of ones still fading out, or every one when they're always shown.
function ns.EachTreasurePath(area, add)
    if area ~= drawnArea then return end
    local always = ns.db.treasurePaths
    for _, found in ipairs(shown) do
        if found.route and (always or found == hovered or found.opacity > 0) then
            add(NAME, found.route, always and 1 or found.opacity)
        end
    end
end

local function hover(found)
    if hovered ~= found then
        hovered = found
        fading = true
        -- Draws a newly hovered outline, still clear: fade() brings it in.
        if not ns.db.treasurePaths then ns.RedrawPaths() end
    end
end

-- Moves each outline towards shown (hovered) or hidden.
local function fade(elapsed)
    local changed, gone = false, false
    local step = elapsed / FADE
    fading = false
    for _, found in ipairs(shown) do
        local target = found == hovered and 1 or 0
        if found.route and found.opacity ~= target then
            found.opacity = target == 1 and min(1, found.opacity + step) or max(0, found.opacity - step)
            changed = true
            if found.opacity == 0 then gone = true end
            if found.opacity ~= target then fading = true end
        end
    end
    if gone then
        ns.RedrawPaths() -- without the ones faded out
    elseif changed then
        ns.FadePaths()
    end
end

-- Tooltip ------------------------------------------------------------------------------------

local function mapTooltip()
    return UIParent:IsVisible() and GameTooltip or WorldMapTooltip
end

local function requirement(kind)
    if kind.skill > 0 and kind.key then
        return format("Requires Lockpicking %d or %s", kind.skill, kind.key)
    elseif kind.skill > 0 then
        return "Requires Lockpicking " .. kind.skill
    elseif kind.key then
        return "Requires " .. kind.key
    end
end

-- Lists these chests in a tooltip.
local function describe(tip, chests)
    local counts, kinds = {}, {}
    for _, chest in ipairs(chests) do
        local kind = chest.kind
        if not counts[kind] then kinds[#kinds + 1] = kind end
        counts[kind] = (counts[kind] or 0) + 1
    end
    sort(kinds, function(a, b) return a.name < b.name end)

    tip:ClearLines()
    local total = #chests
    tip:AddLine("|T" .. ICON .. ":14:14|t " .. (total > 1 and format("%s (%d)", NAME, total) or "Treasure chest"),
        1, 0.82, 0)
    for _, kind in ipairs(kinds) do
        tip:AddDoubleLine(kind.name, counts[kind] > 1 and "x" .. counts[kind] or " ", 1, 1, 1, 1, 1, 1)
        local needs = requirement(kind)
        if needs then tip:AddLine("  " .. needs, 0.6, 0.6, 0.6) end
    end
    tip:Show()
end

local function pinEnter(self)
    hover(self.group)
    local tip = mapTooltip()
    tip:SetOwner(self, "ANCHOR_RIGHT")
    describe(tip, self.group.chests)
end

local function pinLeave(self)
    if hovered == self.group then hover(nil) end
    local tip = mapTooltip()
    if tip:GetOwner() == self then tip:Hide() end
end

-- Pins ---------------------------------------------------------------------------------------

local function acquire(index)
    local pin = pool[index]
    if not pin then
        pin = CreateFrame("Button", nil, WorldMapButton)
        pin.texture = pin:CreateTexture(nil, "OVERLAY")
        pin.texture:SetAllPoints(pin)
        pin.texture:SetTexture(ICON)
        pin:SetScript("OnEnter", pinEnter)
        pin:SetScript("OnLeave", pinLeave)
        pool[index] = pin
    end
    return pin
end

local function draw(area, scale)
    local width, height = WorldMapButton:GetWidth() * scale, WorldMapButton:GetHeight() * scale
    local size = ns.db.mapSize
    local answer = ns.char.treasures and answers[area]
    shown, hovered = answer and answer.groups or {}, nil
    fading = true -- a redraw may have taken the hovered pin away

    for _, found in ipairs(shown) do
        found.px, found.py = found.x * width, found.y * height
    end
    ns.Spread(shown, size, width, height)

    local frameLevel = WorldMapButton:GetFrameLevel() + 3 -- below the quest givers
    for index, found in ipairs(shown) do
        local pin = acquire(index)
        pin.group = found
        pin:SetScale(1 / scale)
        pin:SetWidth(size)
        pin:SetHeight(size)
        pin:SetFrameLevel(frameLevel)
        pin:ClearAllPoints()
        pin:SetPoint("CENTER", WorldMapButton, "TOPLEFT", found.px, -found.py)
        pin:Show()
    end
    for index = #shown + 1, used do pool[index]:Hide() end
    used = #shown

    -- A redraw under the cursor doesn't fire OnEnter again.
    local focus = GetMouseFocus()
    for index = 1, used do
        if pool[index] == focus then pinEnter(focus) end
    end
end

local function update(_, elapsed)
    if fading and not ns.db.treasurePaths then fade(elapsed) end
    -- A new map is drawn at once; the rest is checked every STEP.
    local area = ns.MapKey()
    elapsedSince = elapsedSince + elapsed
    if elapsedSince < STEP and not dirty and area == drawnArea then return end
    elapsedSince = 0
    local map = DragonUI and DragonUI.WorldMap
    local scale = map and map.canvasScale or 1
    local size, width = ns.db.mapSize, WorldMapButton:GetWidth()

    if ns.char.treasures and QuestMapAreas[area] then
        if area ~= shownArea then shownArea, shownAt = area, GetTime() end
        if GetTime() - shownAt >= DELAY then ensure(area, MAP_AGE) end
    else
        shownArea = nil
    end

    if dirty or area ~= drawnArea or size ~= drawnSize or scale ~= drawnScale
        or width ~= drawnWidth then
        dirty = false
        drawnArea, drawnSize, drawnScale, drawnWidth = area, size, scale, width
        draw(area, scale)
        ns.RedrawPaths()
    end
end

-- Minimap ------------------------------------------------------------------------------------

local function spotEnter(pin)
    GameTooltip:SetOwner(pin, "ANCHOR_LEFT")
    describe(GameTooltip, pin.spot.chests)
end

-- The chests the minimap shows on an area, or nil. The same table until they change. Asks the
-- server for them when the answer at hand is old.
function ns.TreasureSpots(area)
    if not (ns.char.treasures and ns.char.treasureMinimap and QuestMapAreas[area]) then return end
    ensure(area, MINIMAP_AGE)
    local answer = answers[area]
    if not answer then return end
    local list = answer.spots
    if not list then
        list = {}
        for i, chest in ipairs(answer.chests) do
            list[i] = { x = chest.mx / MAP_W, y = chest.my / MAP_H, chests = { chest },
                texture = ICON, crop = 0, scale = 1, enter = spotEnter }
        end
        answer.spots = list
    end
    return list
end

-- Setup --------------------------------------------------------------------------------------

function ns.HookTreasures()
    if ns.char.treasures == nil then ns.char.treasures = false end
    ns.db.treasurePaths = ns.db.treasurePaths or false
    if ns.char.treasureMinimap == nil then ns.char.treasureMinimap = true end

    local frame = CreateFrame("Frame", nil, WorldMapButton)
    frame:SetScript("OnUpdate", update)
    -- Chests come and go while the map is closed.
    frame:SetScript("OnShow", function()
        expire(OPEN_AGE)
        dirty = true
        for _, found in ipairs(shown) do found.opacity = 0 end
    end)

    local events = CreateFrame("Frame")
    events:RegisterEvent("CHAT_MSG_ADDON")
    events:RegisterEvent("PLAYER_ENTERING_WORLD")
    events:SetScript("OnEvent", function(_, event, prefix, message, _, sender)
        if event == "PLAYER_ENTERING_WORLD" then
            expire(0) -- another run of a dungeon has other chests
        elseif prefix == PREFIX and sender == UnitName("player") then receive(message) end
    end)
end
