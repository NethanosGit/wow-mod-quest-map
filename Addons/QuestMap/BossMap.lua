-- The bosses on a dungeon's map: a gold skull where each one is, as the server says. Inside the
-- dungeon a boss that is dead has none; from outside there is no telling, and all are shown.

local _, ns = ...

local SKULL = "Interface\\AddOns\\QuestMap\\textures\\rares\\icon_skull"
local GOLD = { 1, 0.78, 0.22 }
local CROP = 0.22                    -- the clear border cut from each side of the icon
local SCALE = 1.25                   -- of the other world map icons' size
local MERGE = 0.7                    -- bosses closer than this many icon sizes share an icon
local PREFIX = "QMP"
local DELAY = 0.2                    -- before asking, so flipping through maps asks once
local TIMEOUT = 5                    -- an unanswered request may be repeated after this
local RETRY = 1.5                    -- after "busy"
local MAP_AGE = 30                   -- seconds an answer serves the map before asking again
local OPEN_AGE = 5                   -- ... and on opening it
local STEP = 0.05                    -- seconds between checks of what the map shows

local floor = math.floor

local pool, used = {}, 0
local drawn = {}                     -- what the pins were last drawn for
local dirty = true
local answers = {}                   -- map key -> { time, signature, list }
local incoming = {}                  -- request id -> the answer being received
local asked = {}                     -- map key -> when a request for it counts as lost
local holdUntil, requests = 0, 0
local unsupported = false            -- the server's module is older than this
local shownKey, shownAt
local elapsedSince = 0

function ns.SetBossesShown(shown)
    ns.char.bosses = shown
    dirty = true
    ns.RefreshRares()
end

-- Whether a creature has a boss's skull on a map, and so needs none as a rare.
function ns.HasBossSkull(key, entry)
    local answer = ns.char.bosses and answers[key]
    return answer and answer.entries[entry]
end

-- Its line in DragonUI's filter menu, on a dungeon's map only.
function ns.BossesMenuEntry()
    if not ns.IsDungeon((ns.MapKey())) then return end
    return {
        text = "Show Dungeon Bosses",
        checked = function() return ns.char.bosses end,
        keepShown = true,
        func = function() ns.SetBossesShown(not ns.char.bosses) end,
    }
end

-- Server -------------------------------------------------------------------------------------

local function ensure(key)
    local now, answer = GetTime(), answers[key]
    if unsupported or ns.ServerOff() or now < holdUntil or (answer and now - answer.time < MAP_AGE)
        or (asked[key] and now < asked[key]) then
        return
    end
    -- An answer that never came in is given up.
    for id, waiting in pairs(incoming) do
        if waiting.key == key then incoming[id] = nil end
    end
    asked[key] = now + TIMEOUT
    requests = requests + 1
    SendAddonMessage(PREFIX, "B:boss" .. requests .. ":" .. key, "WHISPER", UnitName("player"))
end

-- Answers older than `age` seconds are asked for again.
local function expire(age)
    local limit = GetTime() - age
    for _, answer in pairs(answers) do
        if answer.time <= limit then answer.time = -MAP_AGE end
    end
end

local function unescape(text)
    return (text:gsub("%%(%x%x)", function(hex) return string.char(tonumber(hex, 16)) end))
end

local function receive(message)
    local command, id, rest = message:match("^(%u+):([^:]*):?(.*)$")
    if command == "BR" then
        local key = tonumber(rest:match("^(%d+)"))
        if key then incoming[id] = { key = key, rows = {}, names = {}, list = {}, entries = {} } end
    elseif command == "BD" then
        local answer = incoming[id]
        if not answer then return end
        for row in rest:gmatch("[^;]+") do
            answer.rows[#answer.rows + 1] = row
            local entry, low, high, rare, name = row:match("^N,(%d+),(%d+),(%d+),(%d),%d+,(.*)$")
            if entry then
                answer.names[entry] = { entry = tonumber(entry), name = unescape(name), low = low, high = high,
                    rare = rare == "1" }
            else
                local x, y
                entry, x, y = row:match("^(%d+),(%d+),(%d+)$")
                local boss = entry and answer.names[entry]
                if boss then
                    boss.x, boss.y = tonumber(x), tonumber(y)
                    answer.list[#answer.list + 1] = boss
                    answer.entries[boss.entry] = true
                end
            end
        end
    elseif command == "BE" then
        local answer = incoming[id]
        if not answer then return end
        incoming[id] = nil
        asked[answer.key] = nil
        local signature, old = table.concat(answer.rows, ";"), answers[answer.key]
        if old and old.signature == signature then
            old.time = GetTime()
            return
        end
        answers[answer.key] = { time = GetTime(), signature = signature, list = answer.list,
            entries = answer.entries }
        dirty = true
        ns.RefreshRares()
    elseif command == "ERR" and id:match("^boss") then
        if rest == "busy" then
            wipe(asked)
            holdUntil = GetTime() + RETRY
        elseif rest == "unknown" then
            unsupported = true
        end
    end
end

-- Drawing ------------------------------------------------------------------------------------

-- The tooltip DragonUI's map pins use. The full screen world map without it hides UIParent,
-- and GameTooltip with it.
local function mapTooltip()
    return UIParent:IsVisible() and GameTooltip or WorldMapTooltip
end

local function pinEnter(self)
    local tip = mapTooltip()
    tip:SetOwner(self, "ANCHOR_RIGHT")
    tip:ClearLines()
    for _, boss in ipairs(self.bosses) do
        tip:AddLine(boss.name, 1, 0.82, 0)
        tip:AddLine("Level " .. (boss.low == boss.high and boss.low or boss.low .. "-" .. boss.high), 1, 1, 1)
        tip:AddLine(boss.rare and "Rare Boss" or "Boss", 0.8, 0.8, 0.8)
        if boss.rare then ns.AddRareQuestLines(tip, boss.entry, drawn.key) end
    end
    tip:Show()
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
        pin.texture:SetTexture(SKULL)
        pin.texture:SetTexCoord(CROP, 1 - CROP, CROP, 1 - CROP)
        pin.texture:SetVertexColor(unpack(GOLD))
        pin:SetScript("OnEnter", pinEnter)
        pin:SetScript("OnLeave", pinLeave)
        pool[index] = pin
    end
    return pin
end

local function draw(answer, scale)
    local items = {}
    local width, height = WorldMapButton:GetWidth() * scale, WorldMapButton:GetHeight() * scale
    local size = ns.db.mapSize * SCALE
    local reach = size * MERGE
    for _, boss in ipairs(answer and answer.list or items) do
        local px, py = boss.x / 10000 * width, boss.y / 10000 * height
        local home
        for _, item in ipairs(items) do
            local dx, dy = item.px - px, item.py - py
            if dx * dx + dy * dy < reach * reach then
                home = item
                break
            end
        end
        if home then
            home.bosses[#home.bosses + 1] = boss
        else
            items[#items + 1] = { px = px, py = py, bosses = { boss } }
        end
    end

    for index, item in ipairs(items) do
        local pin = acquire(index)
        pin.bosses = item.bosses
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
end

-- Runs only while the world map is open.
local function update(_, elapsed)
    -- A new map is drawn at once; the rest is checked every STEP.
    local key = ns.MapKey()
    elapsedSince = elapsedSince + elapsed
    if elapsedSince < STEP and not dirty and key == drawn.key then return end
    elapsedSince = 0
    local shown = ns.char.bosses and ns.IsDungeon(key)
    if shown then
        if key ~= shownKey then shownKey, shownAt = key, GetTime() end
        if GetTime() - shownAt >= DELAY then ensure(key) end
    else
        shownKey = nil
    end
    local map = DragonUI and DragonUI.WorldMap
    local scale, size, width = map and map.canvasScale or 1, ns.db.mapSize, WorldMapButton:GetWidth()
    if dirty or key ~= drawn.key or size ~= drawn.size or scale ~= drawn.scale or width ~= drawn.width then
        dirty = false
        drawn.key, drawn.size, drawn.scale, drawn.width = key, size, scale, width
        draw(shown and answers[key], scale)
    end
end

-- Setup --------------------------------------------------------------------------------------

function ns.HookBosses()
    if ns.char.bosses == nil then ns.char.bosses = true end

    local frame = CreateFrame("Frame", nil, WorldMapButton)
    frame:SetScript("OnUpdate", update)
    -- Bosses die while the map is closed.
    frame:SetScript("OnShow", function() expire(OPEN_AGE) end)
    local events = CreateFrame("Frame")
    events:RegisterEvent("CHAT_MSG_ADDON")
    events:RegisterEvent("PLAYER_ENTERING_WORLD")
    events:SetScript("OnEvent", function(_, event, prefix, message, _, sender)
        if event == "PLAYER_ENTERING_WORLD" then
            expire(0) -- another run of a dungeon, or none
        elseif prefix == PREFIX and sender == UnitName("player") then
            receive(message)
        end
    end)
end
