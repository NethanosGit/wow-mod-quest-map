-- The settings page (Interface > AddOns > QuestMap, or /qm).

local _, ns = ...

local panel

-- A tick box on a page, reading and writing through get() and set(value).
local function checkbox(page, name, label, y, get, set)
    local box = CreateFrame("CheckButton", "QuestMapOption" .. name, page, "InterfaceOptionsCheckButtonTemplate")
    box:SetPoint("TOPLEFT", 16, y)
    _G[box:GetName() .. "Text"]:SetText(label)
    box:SetScript("OnShow", function(self) self:SetChecked(get()) end)
    box:SetScript("OnClick", function(self) set(self:GetChecked() and true or false) end)
end

local function slider(name, label, key, low, high, y)
    local bar = CreateFrame("Slider", "QuestMapOption" .. name, panel, "OptionsSliderTemplate")
    bar:SetPoint("TOPLEFT", 20, y)
    bar:SetWidth(220)
    bar:SetMinMaxValues(low, high)
    bar:SetValueStep(1)
    _G[bar:GetName() .. "Low"]:SetText(low)
    _G[bar:GetName() .. "High"]:SetText(high)
    local text = _G[bar:GetName() .. "Text"]
    local function show(value) text:SetText(label .. ": " .. value) end
    -- Setting the range or value can fire this before the page is first shown.
    local ready = false
    bar:SetScript("OnShow", function(self)
        ready = false
        self:SetValue(ns.db[key])
        show(ns.db[key])
        ready = true
    end)
    bar:SetScript("OnValueChanged", function(_, value)
        if not ready then return end
        value = math.floor(value + 0.5)
        show(value)
        if ns.db[key] ~= value then
            ns.db[key] = value
            ns.Redraw()
        end
    end)
end

-- A page under QuestMap for each group of map icons, with a tick for each kind.
local function buildServicePage(group)
    local page = CreateFrame("Frame", "QuestMap" .. group .. "Options", InterfaceOptionsFramePanelContainer)
    page.name, page.parent = group, "QuestMap"
    page:Hide()

    local title = page:CreateFontString(nil, "ARTWORK", "GameFontNormalLarge")
    title:SetPoint("TOPLEFT", 16, -16)
    title:SetText(group .. " map icons")

    local categories = {}
    for _, category in ipairs(ns.SERVICES) do
        if category.group == group then categories[#categories + 1] = category end
    end

    local boxes = {}
    local rows = math.ceil(#categories / 2)
    for i, category in ipairs(categories) do
        local column, row = math.floor((i - 1) / rows), (i - 1) % rows
        local box = CreateFrame("CheckButton", "QuestMap" .. group .. i, page, "InterfaceOptionsCheckButtonTemplate")
        box:SetPoint("TOPLEFT", 16 + column * 190, -104 - row * 24)
        box:SetScript("OnShow", function(self)
            _G[self:GetName() .. "Text"]:SetText("|T" .. ns.ServiceIcon(category) .. ":16:16|t " .. category.label)
            self:SetChecked(ns.ServiceShown(category))
        end)
        box:SetScript("OnClick", function(self)
            ns.SetServiceShown(category, self:GetChecked() and true or false)
        end)
        boxes[i] = box
    end

    local function button(text, shown, x)
        local all = CreateFrame("Button", nil, page, "UIPanelButtonTemplate")
        all:SetPoint("TOPLEFT", x, -40)
        all:SetWidth(90)
        all:SetHeight(22)
        all:SetText(text)
        all:SetScript("OnClick", function()
            ns.SetGroupShown(group, shown)
            for _, box in ipairs(boxes) do box:SetChecked(shown) end
        end)
    end
    button("Show all", true, 16)
    button("Hide all", false, 112)

    local minimap = CreateFrame("CheckButton", "QuestMap" .. group .. "Minimap", page,
        "InterfaceOptionsCheckButtonTemplate")
    minimap:SetPoint("TOPLEFT", 16, -68)
    _G[minimap:GetName() .. "Text"]:SetText("Show map icons on the minimap too (all groups)")
    minimap:SetScript("OnShow", function(self) self:SetChecked(ns.char.serviceMinimap) end)
    minimap:SetScript("OnClick", function(self)
        ns.char.serviceMinimap = self:GetChecked() and true or false
    end)

    InterfaceOptions_AddCategory(page)
end

local function buildRarePage()
    local page = CreateFrame("Frame", "QuestMapRareOptions", InterfaceOptionsFramePanelContainer)
    page.name, page.parent = "Rares", "QuestMap"
    page:Hide()

    local title = page:CreateFontString(nil, "ARTWORK", "GameFontNormalLarge")
    title:SetPoint("TOPLEFT", 16, -16)
    title:SetText("Rares, rare elites and dungeon bosses")

    checkbox(page, "Rares", "Show Rares/Elites on the world map", -44,
        function() return ns.char.rares end, ns.SetRaresShown)
    checkbox(page, "RarePaths", "Always show their paths (otherwise only on hover)", -68,
        function() return ns.db.rarePaths end,
        function(shown)
            ns.db.rarePaths = shown
            ns.RefreshRares()
        end)
    checkbox(page, "RareMinimap", "Show them on the minimap too", -92,
        function() return ns.char.rareMinimap end,
        function(shown) ns.char.rareMinimap = shown end)
    checkbox(page, "Bosses", "Show dungeon bosses on the world map", -124,
        function() return ns.char.bosses end, ns.SetBossesShown)

    InterfaceOptions_AddCategory(page)
end

local function buildTreasurePage()
    local page = CreateFrame("Frame", "QuestMapTreasureOptions", InterfaceOptionsFramePanelContainer)
    page.name, page.parent = "Treasures", "QuestMap"
    page:Hide()

    local title = page:CreateFontString(nil, "ARTWORK", "GameFontNormalLarge")
    title:SetPoint("TOPLEFT", 16, -16)
    title:SetText("Treasure chests")

    checkbox(page, "Treasures", "Show treasure chests on the world map", -44,
        function() return ns.char.treasures end, ns.SetTreasuresShown)
    checkbox(page, "TreasurePaths", "Always show their outlines (otherwise only on hover)", -68,
        function() return ns.db.treasurePaths end,
        function(shown)
            ns.db.treasurePaths = shown
            ns.RedrawPaths()
        end)
    checkbox(page, "TreasureMinimap", "Show them on the minimap too", -92,
        function() return ns.char.treasureMinimap end,
        function(shown) ns.char.treasureMinimap = shown end)

    local note = page:CreateFontString(nil, "ARTWORK", "GameFontHighlightSmall")
    note:SetPoint("TOPLEFT", 20, -128)
    note:SetWidth(360)
    note:SetJustifyH("LEFT")
    note:SetText("|TInterface\\AddOns\\QuestMap\\textures\\treasures\\chest:14:14|t  The chests that are up "
        .. "right now. Ones close together share an icon, and the outline goes around them.")

    InterfaceOptions_AddCategory(page)
end

local function buildQuestPage()
    local page = CreateFrame("Frame", "QuestMapQuestOptions", InterfaceOptionsFramePanelContainer)
    page.name, page.parent = "Quests", "QuestMap"
    page:Hide()

    local function header(text, y)
        local line = page:CreateFontString(nil, "ARTWORK", "GameFontNormal")
        line:SetPoint("TOPLEFT", 16, y)
        line:SetText(text)
    end
    -- One of the account's settings.
    local function setting(name, label, key, y)
        checkbox(page, name, label, y, function() return ns.db[key] end, function(value)
            ns.db[key] = value
            ns.Redraw()
        end)
    end

    local title = page:CreateFontString(nil, "ARTWORK", "GameFontNormalLarge")
    title:SetPoint("TOPLEFT", 16, -16)
    title:SetText("Quests")

    header("Quest givers", -44)
    setting("Pins", "Quest giver icons on the minimap", "pins", -58)
    setting("Repeatable", "Repeatable quests on the minimap", "repeatable", -80)
    setting("Trivial", "Low-level quests on the minimap and paths", "trivial", -102)
    setting("Paths", "Paths of moving quest givers", "enabled", -124)
    setting("MinimapPaths", "Paths on the minimap too", "minimap", -146)

    header("Quests started by looted items", -180)
    checkbox(page, "Drops", "Show them on the world map", -194,
        function() return ns.char.drops end, ns.SetDropsShown)
    setting("DropPaths", "Always show their paths (otherwise only on hover)", "dropPaths", -216)

    header("Quest targets that move (patrols, wanderers, several spawn points)", -250)
    setting("ObjectiveMarkers", "Mark them on the world map and minimap, for tracked quests", "objectiveMarkers", -264)
    setting("FollowArrow", "Keep a quest's TomTom waypoint on its target (DragonUI tracker)", "followArrow", -286)

    header("Icons", -320)
    local function legend(texture, label, column, row)
        local line = page:CreateFontString(nil, "ARTWORK", "GameFontHighlightSmall")
        line:SetPoint("TOPLEFT", 20 + column * 180, -322 - row * 16)
        line:SetText("|T" .. texture .. ":14:14|t  " .. label)
    end
    for i, kind in ipairs(ns.KINDS) do
        -- Two columns of five.
        legend(kind.texture, kind.label, math.floor((i - 1) / 5), (i - 1) % 5 + 1)
    end
    legend(ns.TURN_IN, "Turn in (all quests)", 1, 5)
    legend("Interface\\AddOns\\QuestMap\\textures\\icons\\available_mobdrop", "Starts from a looted item", 0, 6)
    legend("Interface\\TargetingFrame\\UI-RaidTargetingIcon_1", "Quest target that moves", 1, 6)

    InterfaceOptions_AddCategory(page)
end

function ns.BuildOptions()
    panel = CreateFrame("Frame", "QuestMapOptions", InterfaceOptionsFramePanelContainer)
    panel.name = "QuestMap"
    panel:Hide() -- so the controls' OnShow runs when the page is first opened

    local title = panel:CreateFontString(nil, "ARTWORK", "GameFontNormalLarge")
    title:SetPoint("TOPLEFT", 16, -16)
    title:SetText("QuestMap")

    slider("MapSize", "World map icon size", "mapSize", 8, 40, -60)
    slider("MinimapSize", "Minimap icon size", "minimapSize", 8, 32, -105)
    slider("Width", "Path line width", "width", 1, 10, -150)

    InterfaceOptions_AddCategory(panel)
    buildQuestPage()
    for _, group in ipairs(ns.GROUPS) do buildServicePage(group) end
    buildRarePage()
    buildTreasurePage()
end

function ns.OpenOptions()
    -- Twice: the first call after login can open the frame on another page.
    InterfaceOptionsFrame_OpenToCategory(panel)
    InterfaceOptionsFrame_OpenToCategory(panel)
end
