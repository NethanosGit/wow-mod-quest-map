-- Quests started by a looted item, on the world map: one icon where the item drops (Drops.lua),
-- beside a rare's skull when the rare drops it, and while the icon is hovered (or always, as set)
-- a gold outline around the places it drops when there are several. Which of those quests you can
-- take comes from the server module mod-quest-map. QuestMap.lua draws the outlines with the paths
-- of moving quest givers.

local _, ns = ...

local DATA = QuestMapDrops or {}   -- area -> { { quest, item, x, y, sources, path, ... }, ... }
local RARE_QUESTS = QuestMapRareQuests or {} -- entry -> { { quest, title, level, chance }, ... }
local RARES = QuestMapRares or {}  -- area -> { { entry, x, y, path, ... }, ... }
local PREFIX = "QMP"
local ICON = "Interface\\AddOns\\QuestMap\\textures\\icons\\available_mobdrop"
local TAG = "|T" .. ICON .. ":14:14|t "
local REPEATABLE, TRIVIAL = 1, 2   -- quest row flags
local DELAY = 0.2                  -- before asking, so flipping through maps asks once
local TIMEOUT = 5                  -- an unanswered request may be repeated after this
local RETRY = 1.5                  -- after "busy"
local MAP_AGE = 30                 -- seconds an answer serves the world map
local OPEN_AGE = 5                 -- ... and on opening the map
local STEP = 0.05                  -- seconds between checks of what the map shows
local MAX_ASK = 200                -- characters of quest ids one request holds at most
local SKULL = 1.25                 -- a rare's skull, in map icon sizes (RareMap.lua)
local SOURCES = 8                  -- a tooltip names this many sources of a quest
local FADE = 0.25                  -- seconds a path takes to fade in or out on hover

local floor = math.floor

local answers = {}                 -- area -> { time, quests = { [id] = { level, flags, title } } }
local incoming = {}                -- request id -> the answer being received
local asked = {}                   -- area -> when a request for it counts as lost
local holdUntil, requests = 0, 0
local sent = {}                    -- request id -> when it was sent
local invalidated = -1             -- when the quests last changed
local pool, used = {}, 0
local shown = {}                   -- the rows of Drops.lua drawn on the map on screen
local drawn = {}                   -- what they were last drawn for
local dirty = true
local shownArea, shownAt
local hovered                      -- the item of the pin under the cursor
local elapsedSince = 0
local questLists = {}              -- area -> the quest ids asked about there, "id,id,..."

-- Settings -----------------------------------------------------------------------------------

function ns.SetDropsShown(value)
    ns.char.drops = value
    dirty = true
end

function ns.DropsMenuEntry()
    return {
        text = "Show Quest Item Drops",
        checked = function() return ns.char.drops end,
        keepShown = true,
        func = function() ns.SetDropsShown(not ns.char.drops) end,
    }
end

-- Server -------------------------------------------------------------------------------------

local function unescape(text)
    return (text:gsub("%%(%x%x)", function(hex) return string.char(tonumber(hex, 16)) end))
end

-- The English title is for a quest the server hasn't listed.
local function questLine(title, level)
    local color = GetQuestDifficultyColor(level)
    return format("%s[%d] %s", TAG, level, title), color.r, color.g, color.b
end

local function receive(message)
    local command, id, rest = message:match("^(%u+):([^:]*):?(.*)$")
    if command == "IR" then
        local area = tonumber(rest:match("^(%d+)"))
        if area then incoming[id] = { area = area, quests = {} } end
    elseif command == "ID" then
        local answer = incoming[id]
        if not answer then return end
        for row in rest:gmatch("[^;]+") do
            local quest, level, flags, title = row:match("^I,(%d+),(%-?%d+),(%d+),(.*)$")
            if quest then
                answer.quests[tonumber(quest)] =
                    { id = tonumber(quest), level = tonumber(level), flags = tonumber(flags), title = unescape(title) }
            end
        end
    elseif command == "IE" then
        local answer = incoming[id]
        if not answer then return end
        incoming[id] = nil
        asked[answer.area] = nil
        -- One asked for before the quests last changed is shown, but asked for again.
        local stale = (sent[id] or 0) <= invalidated
        sent[id] = nil
        answers[answer.area] = { time = stale and -MAP_AGE or GetTime(), quests = answer.quests }
        dirty = true
    elseif command == "ERR" and rest == "busy" and id:match("^drop") then
        wipe(asked)
        holdUntil = GetTime() + RETRY
    end
end

-- The quests the server is asked about for an area: those its drops start, and those its rares'
-- loot does (for their tooltips).
local function questList(area)
    local list = questLists[area]
    if list then return list end
    local ids, seen = {}, {}
    local function add(id)
        if not seen[id] then
            seen[id] = true
            ids[#ids + 1] = id
        end
    end
    for _, row in ipairs(DATA[area] or {}) do add(row[1]) end
    for _, spawn in ipairs(RARES[area] or {}) do
        for _, drop in ipairs(RARE_QUESTS[spawn[1]] or {}) do add(drop[1]) end
    end
    table.sort(ids)
    list = table.concat(ids, ",")
    if #list > MAX_ASK then -- far more than any map has; cut on a whole id
        list = list:sub(1, MAX_ASK + 1):match("^(.*),") or ""
    end
    questLists[area] = list
    return list
end

local function ensure(area)
    local now, answer = GetTime(), answers[area]
    if ns.ServerOff() or now < holdUntil or (answer and now - answer.time < MAP_AGE) or (asked[area] and now < asked[area]) then
        return
    end
    local list = questList(area)
    if list == "" then return end
    -- An answer that never came in is given up.
    for id, waiting in pairs(incoming) do
        if waiting.area == area then incoming[id] = nil end
    end
    asked[area] = now + TIMEOUT
    requests = requests + 1
    sent["drop" .. requests] = now
    SendAddonMessage(PREFIX, "I:drop" .. requests .. ":" .. area .. ":" .. list, "WHISPER", UnitName("player"))
end

-- Answers older than `age` seconds are asked for again.
local function expire(age)
    local limit = GetTime() - age
    for _, answer in pairs(answers) do
        if answer.time < limit then answer.time = -MAP_AGE end
    end
end

-- Quests changed: what was answered no longer holds. Wait for the server to catch up.
function ns.InvalidateDrops()
    for _, answer in pairs(answers) do answer.time = -MAP_AGE end
    invalidated = GetTime()
    holdUntil = GetTime() + 1
end

-- What to show -------------------------------------------------------------------------------

local function dragonConfig()
    local map = DragonUI and DragonUI.WorldMap
    return map and map:Config() or {}
end

-- The quest of a row, if the settings (ours and DragonUI's quest giver filters) show it.
local function questFor(row, answer, config)
    local quest = answer.quests[row[1]]
    if quest and (config.trivialQuests == true or floor(quest.flags / TRIVIAL) % 2 == 0)
        and (config.repeatableQuests ~= false or floor(quest.flags / REPEATABLE) % 2 == 0) then
        return quest
    end
end

-- Calls add(name, path, opacity) for each outline or patrol path to show on the area: those of
-- the hovered drop and of ones still fading out, or of every drop when they're always shown.
function ns.EachDropPath(area, add)
    if area ~= drawn.area then return end
    local always = ns.db.dropPaths
    for _, item in ipairs(shown) do
        if always or item == hovered or item.opacity > 0 then
            for i = 6, #item.row do add(item.quest.title, item.row[i], always and 1 or item.opacity) end
        end
    end
end

local function hover(item)
    if hovered ~= item then
        hovered = item
        -- Draws a newly hovered drop's paths, still clear: fade() brings them in.
        if not ns.db.dropPaths then ns.RedrawPaths() end
    end
end

-- Moves each drop's paths towards shown (hovered) or hidden.
local function fade(elapsed)
    if ns.db.dropPaths then return end
    local changed, gone = false, false
    for _, item in ipairs(shown) do
        local target = item == hovered and 1 or 0
        if item.opacity ~= target then
            local step = elapsed / FADE
            item.opacity = target == 1 and math.min(1, item.opacity + step) or math.max(0, item.opacity - step)
            changed = true
            if item.opacity == 0 then gone = true end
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

local RANKS = { [1] = "Elite", [2] = "Rare Elite", [3] = "Boss", [4] = "Rare" }

local function describe(source)
    local kind, name, low, high, rank, chance, container = unpack(source)
    if kind == 1 then
        local level = low == high and low or (low .. "-" .. high)
        name = format("%s (%s%s)", name, level, RANKS[rank] and " " .. RANKS[rank] or "")
    end
    return name, chance .. "%", container
end

local function pinEnter(self)
    hover(self.item)
    local row, quest = self.item.row, self.item.quest
    local tip = mapTooltip()
    tip:SetOwner(self, "ANCHOR_RIGHT")
    tip:ClearLines()
    tip:AddLine(questLine(quest.title, quest.level))
    tip:AddLine("Starts from: " .. row[2], 1, 1, 1)
    local sources = row[5]
    for i = 1, math.min(#sources, SOURCES) do
        local name, chance, container = describe(sources[i])
        tip:AddDoubleLine(name, chance, 0.8, 0.8, 0.8, 0.8, 0.8, 0.8)
        if container ~= "" then tip:AddLine("  inside " .. container, 0.6, 0.6, 0.6) end
    end
    if #sources > SOURCES then
        tip:AddLine(format("... and %d more", #sources - SOURCES), 0.6, 0.6, 0.6)
    end
    tip:Show()
end

local function pinLeave(self)
    if hovered == self.item then hover(nil) end
    local tip = mapTooltip()
    if tip:GetOwner() == self then tip:Hide() end
end

-- The rows a rare's tooltip gets (RareMap.lua): every quest its loot starts, greyed when you
-- can't take it now, as the server last said for that area.
function ns.AddRareQuestLines(tip, entry, area)
    local answer = area and answers[area]
    -- A minimap skull's area may not have been asked about yet; the next hover has it.
    if area and not answer and RARE_QUESTS[entry] then ensure(area) end
    for _, drop in ipairs(RARE_QUESTS[entry] or {}) do
        local id, title, level, chance = unpack(drop)
        local quest = answer and answer.quests[id]
        if quest then title, level = quest.title, quest.level end
        if level <= 0 then level = UnitLevel("player") end -- scales with the player
        local text, r, g, b = questLine(title, level)
        if answer and not quest then
            text, r, g, b = text .. " (not available)", 0.5, 0.5, 0.5
        end
        tip:AddLine("Starts quest (" .. chance .. "% drop):", 1, 0.82, 0)
        tip:AddLine(text, r, g, b)
    end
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

-- Where the skull of a rare that drops the quest is, the one nearest the row's own place. Only
-- rares that are alive have a skull.
local function skullOf(area, row)
    if not ns.char.rares then return end
    local best, bestSq
    for _, spawn in ipairs(ns.RareSpawns(area) or {}) do
        for _, drop in ipairs(RARE_QUESTS[spawn[1]] or {}) do
            if drop[1] == row[1] then
                local dx, dy = spawn[2] - row[3], spawn[3] - row[4]
                local distanceSq = dx * dx + dy * dy
                if not bestSq or distanceSq < bestSq then best, bestSq = spawn, distanceSq end
            end
        end
    end
    return best
end

local function draw(area, scale)
    local config = dragonConfig()
    local width, height = WorldMapButton:GetWidth() * scale, WorldMapButton:GetHeight() * scale
    local size = ns.db.mapSize
    local answer = answers[area]
    local free, beside, taken = {}, {}, {}
    -- A redraw of the same map, such as for a new answer, doesn't restart a fade.
    local opacity = {}
    for _, item in ipairs(shown) do opacity[item.row] = item.opacity end
    shown, hovered = {}, nil
    if ns.char.drops and config.questGivers ~= false and answer then
        for _, row in ipairs(DATA[area] or {}) do
            local quest = questFor(row, answer, config)
            if quest then
                local item = { row = row, quest = quest, opacity = opacity[row] or 0 }
                -- Beside the skull of a rare that is alive; otherwise, as for any other drop, at
                -- the place the item drops.
                local skull = skullOf(area, row)
                if skull then
                    -- Up and to the right of the skull; further quests of one rare in a row.
                    local n = taken[skull] or 0
                    taken[skull] = n + 1
                    item.px = skull[2] / 10000 * width + size * (SKULL * 0.5 + 0.2 + n * 0.8)
                    item.py = skull[3] / 10000 * height - size * SKULL * 0.45
                    beside[#beside + 1] = item
                else
                    item.px, item.py = row[3] / 10000 * width, row[4] / 10000 * height
                    free[#free + 1] = item
                end
                shown[#shown + 1] = item
            end
        end
    end

    ns.Spread(free, size, width, height)
    local count = 0
    for _, list in ipairs({ free, beside }) do
        for _, item in ipairs(list) do
            count = count + 1
            local pin = acquire(count)
            pin.item = item
            pin:SetScale(1 / scale)
            pin:SetWidth(size)
            pin:SetHeight(size)
            -- Above the rare skulls, below the quest givers.
            pin:SetFrameLevel(WorldMapButton:GetFrameLevel() + 3)
            pin:ClearAllPoints()
            pin:SetPoint("CENTER", WorldMapButton, "TOPLEFT", item.px, -item.py)
            pin:Show()
        end
    end
    for index = count + 1, used do pool[index]:Hide() end
    used = count

    -- A redraw under the cursor doesn't fire OnEnter again.
    local focus = GetMouseFocus()
    for index = 1, used do
        if pool[index] == focus then pinEnter(focus) end
    end
end

local function update(_, elapsed)
    fade(elapsed)
    -- A new map is drawn at once; the rest is checked every STEP.
    local area = ns.MapKey()
    elapsedSince = elapsedSince + elapsed
    if elapsedSince < STEP and not dirty and area == drawn.area then return end
    elapsedSince = 0
    local map = DragonUI and DragonUI.WorldMap
    local scale = map and map.canvasScale or 1
    local size = ns.db.mapSize
    if area ~= shownArea then shownArea, shownAt = area, GetTime() end
    if DATA[area] and ns.char.drops and GetTime() - shownAt >= DELAY then ensure(area) end

    local config = dragonConfig()
    local width = WorldMapButton:GetWidth()
    local filters = tostring(config.questGivers) .. tostring(config.trivialQuests)
        .. tostring(config.repeatableQuests) .. tostring(ns.char.rares) .. ns.RareVersion()
    if dirty or area ~= drawn.area or size ~= drawn.size or scale ~= drawn.scale
        or width ~= drawn.width or filters ~= drawn.filters then
        dirty = false
        drawn.area, drawn.size, drawn.scale = area, size, scale
        drawn.width, drawn.filters = width, filters
        draw(area, scale)
        ns.RedrawPaths()
    end
end

-- Setup --------------------------------------------------------------------------------------

function ns.HookDrops()
    if ns.char.drops == nil then ns.char.drops = true end
    ns.db.dropPaths = ns.db.dropPaths or false

    local frame = CreateFrame("Frame", nil, WorldMapButton)
    frame:SetScript("OnUpdate", update)
    -- Looting the item or finishing a quest while the map was closed shows on the next opening.
    frame:SetScript("OnShow", function()
        expire(OPEN_AGE)
        dirty = true
        for _, item in ipairs(shown) do item.opacity = 0 end
    end)

    local events = CreateFrame("Frame")
    events:RegisterEvent("CHAT_MSG_ADDON")
    events:SetScript("OnEvent", function(_, _, prefix, message, _, sender)
        if prefix == PREFIX and sender == UnitName("player") then receive(message) end
    end)
end
