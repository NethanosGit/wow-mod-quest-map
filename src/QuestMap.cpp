/*
 * mod-quest-map
 *
 * The 3.3.5 client only knows the creatures and objects the server has sent it, the ones within
 * visibility range (100 yards on a continent), so a map addon can't show where quests are to be
 * had. This module answers it with the quest givers on the zone map it shows whose quests the
 * player can pick up now, checked the way the core decides on a giver's yellow or blue "!".
 *
 * Wire format, both directions: "<COMMAND>:<request id>:<field>:<field>..." after the addon
 * prefix and a tab. Rows inside a field are separated by ';' and their values by ','.
 *
 *   HELLO:<req>:<protocol>   -> HI:<req>:<version>:<flags>
 *   A:<req>:<map area>       -> AR:<req>:<map area>:<givers>, any number of AD rows, AE:<req>
 *       G,<n>,<x>,<y>,<name>                   a quest giver; x and y in 1/10000 of the map
 *       Q,<n>,<quest>,<level>,<flags>,<title>  one of giver n's quests (QuestFlags)
 *   I:<req>:<map area>:<quest>,<quest>,...
 *                            -> IR:<req>:<map area>:<quests>, any number of ID rows, IE:<req>
 *       I,<quest>,<level>,<flags>,<title>      one of the asked quests, started by an item, that the
 *                                              player can take; the addon knows where the item
 *                                              drops, and asks only about the quests of that map
 *   T:<req>:<map area>       -> TR:<req>:<map area>:<chests>, any number of TD rows, TE:<req>
 *       N,<entry>,<skill>,<key>,<name>         a kind of treasure chest: Lockpicking it needs
 *                                              (0 none) and its key item's name ("-" none)
 *       C,<entry>,<x>,<y>                      a chest of that kind that is up now
 *   TG:0, unasked: a treasure chest near the player is gone, for one who has sent a T request
 *   R:<req>:<map area>       -> RR:<req>:<map area>:<count>, any number of RD rows, RE:<req>
 *       <entry>,<x>,<y>                        a rare creature that is alive on the map now (or has
 *                                              not been killed and waits for its grid to load), at
 *                                              the spawn point it is up at. The addon knows the
 *                                              paths from each spawn point
 *       N,<entry>,<level>,<max level>,<elite>,<type>,<name>
 *                                              in a dungeon, before the first of each: what the
 *                                              addon doesn't know of it (<elite> 1 a rare elite)
 *   B:<req>:<map area>       -> BR:<req>:<map area>:<bosses>, any number of BD rows, BE:<req>
 *       N,<entry>,... and <entry>,<x>,<y>      the bosses on a dungeon's map, as for R: those still
 *                                              alive in the player's own instance, or from outside
 *                                              of it all of them; <elite> 1 is a boss that is a
 *                                              rare of either kind. Those only a script brings out
 *                                              (QuestMapMaps.h) stay until their encounter is done
 *   O:<req>:<quest>,<quest>,...
 *                            -> OR:<req>:<count>, any number of OD rows, OE:<req>
 *       <quest>,<objective>,<entry>,<map area>,<x>,<y>,<state>,<name>
 *                                              for each open objective of the asked quests whose
 *                                              creature moves about (patrols, wanders far or has
 *                                              several spawn points), the nearest one on the
 *                                              player's map. <objective> 0-3 a creature objective,
 *                                              4-9 an item one (dropped by the creature). <state>
 *                                              0 alive where it stands now, 1 alive at its spawn
 *                                              point (no player near, so not loaded), 2 dead and
 *                                              waiting to respawn at its spawn point
 *
 * <map area> is a WorldMapArea.dbc id: GetCurrentMapAreaID() - 1 on the client. Dalaran and most
 * dungeons have a map for each floor, asked for as id * 1000 + floor (GetCurrentMapDungeonLevel(),
 * less 1 where DungeonUsesTerrainMap()). The starting zone, cave and dungeon maps a client patch
 * adds have ids the server's own files lack (QuestMapMaps.h). A dungeon's rares and chests are
 * those of the instance the player is in: from outside there are none to tell of. The answers use
 * other words than the requests because without this module the server hands the addon its own
 * whisper back, and that must never read as an answer.
 *
 * Addon messages arrive as CMSG_MESSAGECHAT on the world thread, so requests are answered
 * straight from the hook.
 *
 * Released under the MIT License.
 */

#include "Chat.h"
#include "ConditionMgr.h"
#include "Config.h"
#include "CreatureGroups.h"
#include "DBCFileLoader.h"
#include "DBCStores.h"
#include "DatabaseEnv.h"
#include "GameEventMgr.h"
#include "GameObject.h"
#include "GameTime.h"
#include "InstanceScript.h"
#include "Log.h"
#include "Map.h"
#include "MapMgr.h"
#include "MotionMaster.h"
#include "ObjectAccessor.h"
#include "ObjectMgr.h"
#include "Player.h"
#include "PoolMgr.h"
#include "QuestDef.h"
#include "QuestMapMaps.h"
#include "ScriptMgr.h"
#include "StringFormat.h"
#include "Timer.h"
#include "Util.h"
#include "World.h"
#include "WorldConfig.h"
#include "WorldPacket.h"
#include "WorldSession.h"
#include <algorithm>
#include <array>
#include <charconv>
#include <cmath>
#include <limits>
#include <map>
#include <set>
#include <string_view>
#include <unordered_map>
#include <unordered_set>
#include <vector>

namespace QuestMap
{
    namespace
    {
        // Addon message prefix; the client sends "QMP\t<command>" as a whisper to itself.
        constexpr char const* PREFIX = "QMP";

        // Bumped when a message changes shape. The addon ignores the server on a mismatch.
        constexpr uint32 PROTOCOL_VERSION = 2;

        // Leaves room for the prefix and tab inside the client's 255-byte chat message limit.
        constexpr std::size_t MAX_PAYLOAD = 240;

        // Capability bits in the HI answer.
        enum HelloFlags : uint32
        {
            HELLO_GIVERS = 0x1, // A lists a map's quest givers
            HELLO_ITEMS  = 0x2, // I lists the quests started by items
            HELLO_TREASURES = 0x4, // T lists the treasure chests that are up on a map
            HELLO_RARES = 0x8, // R lists the rare creatures that are alive on a map
            HELLO_OBJECTIVES = 0x10, // O tells where the moving targets of quests are now
            HELLO_BOSSES = 0x20, // B lists the bosses on a dungeon's map
        };

        // The state field of an O row.
        enum TargetState : uint32
        {
            TARGET_LIVE = 0,    // alive, where it stands now
            TARGET_SPAWN = 1,   // alive at its spawn point: no player is near, so it isn't loaded
            TARGET_RESPAWN = 2, // dead, waiting to respawn at its spawn point
        };

        // More quests than this in one O request are left out (the quest log holds 25).
        constexpr std::size_t MAX_OBJECTIVE_QUESTS = 25;

        // A creature that wanders further than this from its spawn point, in yards, moves about.
        constexpr float MOVING_WANDER = 15.0f;

        // The flags field of a Q row.
        enum QuestFlags : uint32
        {
            QUEST_REPEATABLE = 0x1, // a daily or repeatable quest: a blue "!"
            QUEST_TRIVIAL    = 0x2, // far below the player's level: the core greys its "!"
            // The kind of quest, for addons with an icon for each. They don't change the above.
            QUEST_DAILY      = 0x4,
            QUEST_WEEKLY     = 0x8,
            QUEST_MONTHLY    = 0x10,
            QUEST_EVENT      = 0x20, // holiday or other game event quest
            QUEST_PVP        = 0x40,
            QUEST_OBJECT     = 0x80, // offered by an object, not a creature
        };

        // More givers than this on one map are left out (a capital city has about sixty).
        constexpr std::size_t MAX_GIVERS = 200;

        // More chests than this on one map are left out (the busiest zone has far fewer up).
        constexpr std::size_t MAX_CHESTS = 400;

        // More quests than this in one I request are left out (one message holds about 40).
        constexpr std::size_t MAX_ITEM_QUESTS = 64;

        // creature_template.rank of the creatures the addon marks with a skull.
        constexpr uint32 RANK_RARE_ELITE = 2;
        constexpr uint32 RANK_RARE = 4;

        // A chest object is treasure when its name holds one of these, and its loot holds more
        // than quest items. Names alone set chests apart from the other objects of their type.
        constexpr std::array<std::string_view, 8> TREASURE_NAMES = {
            "chest", "footlocker", "strongbox", "lockbox", "coffer", "trunk", "treasure", "cache",
        };

        // Dalaran's row in WorldMapArea.dbc has no corners: DungeonMap.dbc has those of its
        // floors, the only ones on Northrend's own map. Floor 1 is the city, 2 the Underbelly
        // below it, told apart by height.
        constexpr uint32 DALARAN_AREA = 504;
        constexpr uint32 DALARAN_ZONE = 4395;
        constexpr uint32 MAP_NORTHREND = 571;
        constexpr float DALARAN_STREETS = 628.0f;
        constexpr uint32 FLOOR_AREA_FACTOR = 1000;

        // Two spawns of one giver closer than this share of the map are one pin.
        constexpr float SAME_PLACE = 0.01f;

        // Each answer walks a map's givers and their quests on the world thread, and addon
        // whispers are never muted by the chat flood check, so each character gets a small budget.
        constexpr float REQUEST_BURST = 8.0f;
        constexpr float REQUEST_RATE = 1.0f;

        constexpr uint32 IP_PROGRESSION_QUEST_BASE = 66000;
        constexpr uint8 IP_STATE_MAX = 18;
        constexpr uint8 IP_STATE_TBC = 8;
        constexpr uint8 IP_STATE_QUEL_DANAS = 12;
        constexpr uint8 IP_STATE_WOTLK = 13;
        constexpr uint8 IP_STATE_NEVER = 255;

        constexpr uint32 MAP_OUTLAND = 530;
        constexpr uint32 MAP_EBON_HOLD = 609;
        constexpr uint32 ZONE_ISLE_OF_QUEL_DANAS = 4080;
        constexpr std::array<uint32, 6> ZONES_OPEN_ON_OUTLAND_MAP = {
            3430, // Eversong Woods
            3433, // Ghostlands
            3487, // Silvermoon City
            3524, // Azuremyst Isle
            3525, // Bloodmyst Isle
            3557, // The Exodar
        };

        // When mod-individual-progression's visibility scripts (IndividualProgressionAwareness.cpp)
        // show a creature or object: from progression state `from` and before state `before`
        // (0 = no bound). `passedBefore`: the bound is a !hasPassedProgression() check, which
        // IndividualProgression.ProgressionLimit can lift; the pre_* scripts use isBeforeProgression().
        // npc_ipp_zg and npc_ipp_za take their state from the config. The same table as
        // mod-retail-professions' (RetailProfessionsIndex.cpp).
        struct ProgressionGate
        {
            std::string_view script;
            uint8 from;
            uint8 before;
            bool passedBefore;
        };
        constexpr std::array<ProgressionGate, 26> PROGRESSION_GATES = {{
            { "gobject_ipp_preaq",    3,  0, false },
            { "gobject_ipp_aqwar",    4,  5, true },
            { "gobject_ipp_si",       6,  7, true },
            { "gobject_ipp_naxx40",   6,  0, false },
            { "gobject_ipp_pre_tbc",  0,  8, false },
            { "gobject_ipp_tbc",      8,  0, false },
            { "gobject_ipp_tbc_t4",   12, 0, false },
            { "gobject_ipp_wotlk",    13, 0, false },
            { "npc_ipp_preaq",        3,  0, false },
            { "npc_ipp_we",           3,  4, true },
            { "npc_ipp_aq",           5,  0, false },
            { "npc_ipp_aqwewar",      3,  5, true },
            { "npc_ipp_aqwar",        4,  5, true },
            { "npc_ipp_si",           6,  7, true },
            { "npc_ipp_pre_naxx40",   0,  6, false },
            { "npc_ipp_naxx40",       6,  0, false },
            { "npc_ipp_pre_tbc",      0,  8, false },
            { "npc_ipp_tbc",          8,  0, false },
            { "npc_ipp_tbc_pre_t3",   0,  10, true },
            { "npc_ipp_tbc_t3",       10, 0, false },
            { "npc_ipp_pre_wotlk",    0,  13, false },
            { "npc_ipp_wotlk",        13, 0, false },
            { "npc_ipp_wotlk_ulduar", 14, 0, false },
            { "npc_ipp_wotlk_totc",   15, 0, false },
            { "npc_ipp_wotlk_icc",    16, 0, false },
            { "npc_ipp_ds2",          3,  0, false },
        }};

        struct Config
        {
            bool enabled = true;
            bool saveZoneData = true;
            uint32 maxPinsPerGiver = 3;
            uint32 movingTargetMaxPlaces = 3;
            bool hideLockedContinents = true;
            bool progressionEnabled = false; // IndividualProgression.Enable
            uint8 progressionLimit = 0;      // IndividualProgression.ProgressionLimit
            uint8 zulGurubState = 3;         // IndividualProgression.RequiredZulGurubProgression
            uint8 zulAmanState = 12;         // IndividualProgression.RequiredZulAmanProgression
        };

        // One spawn of a quest giver, placed on a zone map.
        struct Giver
        {
            uint32 entry = 0;
            bool object = false;
            uint32 map = 0;
            uint32 zone = 0;
            uint16 x = 0; // 1/10000 of the map, from the left
            uint16 y = 0; // ... and from the top
            uint32 phaseMask = PHASEMASK_NORMAL;
            uint32 spawnMask = 0; // the difficulties of a dungeon it spawns in
            float worldX = 0.0f;
            float worldY = 0.0f;
            float worldZ = 0.0f;
            // The game events the spawn is listed under: > 0 out only while that one runs, < 0 gone
            // while it runs.
            std::vector<int16> events;
            // Shown only from / before these progression states (PROGRESSION_GATES); 0 = no bound.
            uint8 ipFrom = 0;
            uint8 ipBefore = 0;
        };

        // One of the places a treasure chest can be.
        struct Chest
        {
            Giver place; // where it is and who can see it
            ObjectGuid::LowType spawn = 0;
            uint32 pool = 0; // the spawn pool that picks it; 0 = always meant to be there
        };

        // One of the places a rare creature can spawn.
        struct Rare
        {
            Giver place; // where it is and who can see it
            ObjectGuid::LowType spawn = 0;
            bool pooled = false; // picked by a spawn pool
            Maps::ScriptBoss const* script = nullptr; // a boss with no spawn: its script brings it out
            // Of a boss that has a level 60 version of its own (mod-individual-progression's Naxxramas
            // and Onyxia): -1 that one, 1 the stock one. 0 = there is only the one.
            int8 version = 0;
        };

        // One spawn of a creature a quest objective asks for, or of one that drops an objective's item.
        struct Target
        {
            Giver place; // who can see it; its x and y on a map are not used
            ObjectGuid::LowType spawn = 0;
            float x = 0.0f; // the spawn point, in world coordinates
            float y = 0.0f;
            float z = 0.0f;
            bool pooled = false;  // picked by a spawn pool
            bool located = false; // place.zone is known, saved or worked out
        };

        // What it takes to open a kind of treasure chest.
        struct Treasure
        {
            uint32 skill = 0; // Lockpicking; 0 = none opens it
            uint32 key = 0;   // the item that opens it; 0 = none
        };

        // A zone map (a WorldMapArea row): the zone it draws and its corners in world coordinates.
        struct MapArea
        {
            uint32 id = 0;
            uint32 map = 0;
            uint32 zone = 0;
            float left = 0.0f;   // world y at the map's left edge
            float right = 0.0f;
            float top = 0.0f;    // world x at the map's top edge
            float bottom = 0.0f;
            // The heights a floor takes its spawns from; a zone map takes every height.
            float minHeight = std::numeric_limits<float>::lowest();
            float maxHeight = std::numeric_limits<float>::max();
            // A starting zone's map covers only these areas of its zone; empty = the whole zone.
            std::unordered_set<uint32> areas;
            // A cave, or a floor of a dungeon with several: its lists hold everything within its
            // corners until it is first asked for, when Sift() keeps what is really in it.
            bool sifted = true;
            std::vector<Giver> givers;
            std::vector<Chest> chests; // every place a treasure chest can be, up or not
            std::vector<Rare> rares;   // every place a rare creature can spawn, alive or not
            std::vector<Rare> bosses;  // a dungeon's
        };

        // The zone and area a spawn stands in.
        struct Place
        {
            uint32 zone = 0;
            uint32 area = 0;
        };

        struct SessionState
        {
            float tokens = REQUEST_BURST;
            uint32 lastRefill = 0;
        };

        Config sConfig;
        std::unordered_map<uint32, MapArea> sAreas; // WorldMapArea id (or floor of one) -> map
        std::unordered_set<uint32> sEventQuests;
        std::map<uint32, std::vector<uint32>> sItemQuests; // quest -> the items that start it
        std::unordered_map<ObjectGuid::LowType, SessionState> sSessions;
        std::unordered_map<uint32, Treasure> sTreasures; // gameobject entry -> its lock
        // Budgets of their own, so that I and T requests don't use up that of A.
        std::unordered_map<ObjectGuid::LowType, SessionState> sItemSessions;
        std::unordered_map<ObjectGuid::LowType, SessionState> sChestSessions;
        std::unordered_map<ObjectGuid::LowType, SessionState> sRareSessions;
        std::unordered_map<ObjectGuid::LowType, SessionState> sBossSessions;
        std::unordered_map<ObjectGuid::LowType, SessionState> sObjectiveSessions;

        // Quest targets: the zone maps of each zone (no floors), the spawns of each creature an
        // objective counts, which of those creatures move about, and for each objective creature
        // and item the creatures that give credit for it or drop it.
        std::unordered_map<uint32, std::vector<uint32>> sZoneAreas;
        std::unordered_map<uint32, std::vector<Target>> sTargets;
        std::unordered_set<uint32> sMovingEntries;
        std::unordered_map<uint32, std::vector<uint32>> sCreditSources;
        std::unordered_map<uint32, std::vector<uint32>> sItemDroppers;

        // Caves and dungeons (QuestMapMaps.h), by the map they are on: a cave's map id, or a
        // dungeon's and those of its floors.
        std::unordered_map<uint32, std::vector<uint32>> sCaves;
        std::unordered_map<uint32, std::vector<uint32>> sDungeons;

        // ---- transport -------------------------------------------------------------------------

        void Send(Player* player, std::string const& payload)
        {
            if (!player || !player->GetSession())
                return;

            std::string full = std::string(PREFIX) + "\t" + payload;
            WorldPacket data;
            ChatHandler::BuildChatPacket(data, CHAT_MSG_WHISPER, LANG_ADDON, player, player, full);
            player->GetSession()->SendPacket(&data);
        }

        // Sends "<header>:<row>;<row>;..." in as many messages as it takes, never splitting a row.
        void SendRows(Player* player, std::string const& header, std::vector<std::string> const& rows)
        {
            std::string line;
            std::size_t const budget = MAX_PAYLOAD - header.size() - 1;
            for (std::string const& row : rows)
            {
                if (!line.empty() && line.size() + 1 + row.size() > budget)
                {
                    Send(player, header + ":" + line);
                    line.clear();
                }
                if (!line.empty())
                    line += ';';
                line += row;
            }
            if (!line.empty())
                Send(player, header + ":" + line);
        }

        void SendError(Player* player, std::string const& req, std::string_view what)
        {
            Send(player, "ERR:" + req + ":" + std::string(what));
        }

        std::vector<std::string_view> Split(std::string_view text, char sep)
        {
            std::vector<std::string_view> parts;
            std::size_t start = 0;
            while (true)
            {
                std::size_t pos = text.find(sep, start);
                if (pos == std::string_view::npos)
                {
                    parts.push_back(text.substr(start));
                    break;
                }
                parts.push_back(text.substr(start, pos - start));
                start = pos + 1;
            }
            return parts;
        }

        bool ParseUInt(std::string_view text, uint32& out)
        {
            if (text.empty())
                return false;
            auto result = std::from_chars(text.data(), text.data() + text.size(), out, 10);
            return result.ec == std::errc{} && result.ptr == text.data() + text.size();
        }

        // Names travel inside ','/';'/':' separated fields: those, '|' and '%' become %XX, and an
        // empty string becomes "-" (the addon's row parser drops empty values).
        std::string Escape(std::string_view text)
        {
            if (text.empty())
                return "-";

            static char const* const HEX = "0123456789ABCDEF";
            std::string out;
            out.reserve(text.size());
            for (char c : text)
            {
                if (c == ',' || c == ';' || c == ':' || c == '|' || c == '%' || c == '\n' || c == '\r')
                {
                    out += '%';
                    out += HEX[(uint8(c) >> 4) & 0xF];
                    out += HEX[uint8(c) & 0xF];
                }
                else
                    out += c;
            }
            // A lone "-" would read back as empty.
            return out == "-" ? "%2D" : out;
        }

        // A longer row than one message holds would never arrive; a title that long is cut.
        std::string Fit(std::string const& head, std::string_view name, std::size_t budget)
        {
            std::string row = head + Escape(name);
            while (row.size() > budget && !name.empty())
            {
                // Cut on a character boundary: UTF-8 continuation bytes are 10xxxxxx.
                std::size_t cut = name.size() - 1;
                while (cut > 0 && (uint8(name[cut]) & 0xC0) == 0x80)
                    --cut;
                name = name.substr(0, cut);
                row = head + Escape(name);
            }
            return row;
        }

        // ---- the index -------------------------------------------------------------------------

        void LoadSavedZones(std::unordered_map<uint32, Place>& zones, char const* table)
        {
            if (QueryResult result = WorldDatabase.Query("SELECT CAST(guid AS UNSIGNED), CAST(zoneId AS UNSIGNED), "
                "CAST(areaId AS UNSIGNED) FROM {} WHERE zoneId <> 0 AND areaId <> 0", table))
                do
                {
                    Field* fields = result->Fetch();
                    zones[uint32(fields[0].Get<uint64>())] = { uint32(fields[1].Get<uint64>()), uint32(fields[2].Get<uint64>()) };
                } while (result->NextRow());
        }

        // The core's map for a place, with the place's terrain and buildings loaded. The core loads
        // them only after its first look at a place, which then sees no buildings: a spawn in the
        // Undercity would be put in Tirisfal Glades.
        Map* LoadedMap(uint32 mapId, float x, float y)
        {
            Map* map = sMapMgr->CreateBaseMap(mapId);
            map->EnsureGridCreated(Acore::ComputeGridCoord(x, y));
            return map;
        }

        Place FindPlace(uint32 phaseMask, uint32 mapId, float x, float y, float z)
        {
            Place place;
            LoadedMap(mapId, x, y)->GetZoneAndAreaId(phaseMask, place.zone, place.area, x, y, z);
            return place;
        }

        // The quests that belong to a game event, whoever gives them.
        void LoadEventQuests()
        {
            sEventQuests.clear();
            if (QueryResult result = WorldDatabase.Query("SELECT CAST(quest AS UNSIGNED) FROM game_event_creature_quest "
                "UNION SELECT CAST(quest AS UNSIGNED) FROM game_event_gameobject_quest "
                "UNION SELECT CAST(questId AS UNSIGNED) FROM game_event_seasonal_questrelation"))
                do
                {
                    sEventQuests.insert(uint32(result->Fetch()[0].Get<uint64>()));
                } while (result->NextRow());
        }

        void LoadEvents(std::unordered_map<uint32, std::vector<int16>>& events, char const* table)
        {
            if (QueryResult result = WorldDatabase.Query("SELECT CAST(guid AS UNSIGNED), CAST(eventEntry AS SIGNED) FROM {}", table))
                do
                {
                    Field* fields = result->Fetch();
                    events[uint32(fields[0].Get<uint64>())].push_back(int16(fields[1].Get<int64>()));
                } while (result->NextRow());
        }

        void LoadItemQuests()
        {
            sItemQuests.clear();
            for (auto const& [entry, item] : *sObjectMgr->GetItemTemplateStore())
                if (item.StartQuest && sObjectMgr->GetQuestTemplate(item.StartQuest))
                    sItemQuests[item.StartQuest].push_back(entry);
        }

        // Which chest objects are treasure (TREASURE_NAMES), and their locks. Chests that need a
        // quest are not, nor are ore veins and herbs, which are chests to the core as well.
        void LoadTreasures()
        {
            sTreasures.clear();
            std::unordered_set<uint32> loot; // loot ids holding something other than quest items
            if (QueryResult result = WorldDatabase.Query("SELECT DISTINCT CAST(Entry AS UNSIGNED) "
                "FROM gameobject_loot_template WHERE QuestRequired = 0"))
                do
                {
                    loot.insert(uint32(result->Fetch()[0].Get<uint64>()));
                } while (result->NextRow());

            for (auto const& [entry, object] : *sObjectMgr->GetGameObjectTemplates())
            {
                if (object.type != GAMEOBJECT_TYPE_CHEST || !object.chest.consumable || object.chest.questId
                    || !loot.count(object.chest.lootId))
                    continue;

                std::string name = object.name;
                std::transform(name.begin(), name.end(), name.begin(), [](char c) { return charToLower(c); });
                if (std::none_of(TREASURE_NAMES.begin(), TREASURE_NAMES.end(),
                    [&](std::string_view word) { return name.find(word) != std::string::npos; }))
                    continue;

                Treasure treasure;
                bool gathered = false;
                if (LockEntry const* lock = sLockStore.LookupEntry(object.chest.lockId))
                    for (uint8 i = 0; i < MAX_LOCK_CASE; ++i)
                    {
                        if (lock->Type[i] == LOCK_KEY_ITEM)
                            treasure.key = lock->Index[i];
                        else if (lock->Type[i] != LOCK_KEY_SKILL)
                            continue;
                        else if (lock->Index[i] == LOCKTYPE_PICKLOCK)
                            treasure.skill = std::max<uint32>(lock->Skill[i], 1);
                        else if (lock->Index[i] == LOCKTYPE_HERBALISM || lock->Index[i] == LOCKTYPE_MINING
                            || lock->Index[i] == LOCKTYPE_FISHING)
                            gathered = true;
                    }
                if (!gathered)
                    sTreasures.emplace(entry, treasure);
            }
        }

        // Holiday quests join the core's quest relations only while their event runs, so their
        // givers are read from the event tables; Offers() drops the quests while it's off.
        void LoadEventGivers(std::unordered_set<uint32>& givers, char const* table)
        {
            if (QueryResult result = WorldDatabase.Query("SELECT DISTINCT CAST(id AS UNSIGNED) FROM {}", table))
                do
                {
                    givers.insert(uint32(result->Fetch()[0].Get<uint64>()));
                } while (result->NextRow());
        }

        // The progression window a spawn's mod-individual-progression script shows it in.
        void SetProgressionGate(Giver& giver, uint32 scriptId)
        {
            if (!scriptId || !sConfig.progressionEnabled)
                return;

            std::string const& script = sObjectMgr->GetScriptName(scriptId);
            if (script == "npc_ipp_zg" || script == "npc_ipp_za")
            {
                giver.ipFrom = script == "npc_ipp_zg" ? sConfig.zulGurubState : sConfig.zulAmanState;
                return;
            }

            auto gate = std::find_if(PROGRESSION_GATES.begin(), PROGRESSION_GATES.end(),
                [&](ProgressionGate const& g) { return g.script == script; });
            if (gate == PROGRESSION_GATES.end())
                return;

            // hasPassedProgression() is never true for a state past the limit.
            uint8 limit = sConfig.progressionLimit;
            giver.ipFrom = limit && gate->from > limit ? IP_STATE_NEVER : gate->from;
            giver.ipBefore = gate->passedBefore && limit && gate->before > limit ? 0 : gate->before;
        }

        // WorldMapArea.dbc read whole: the core's own store is keyed by zone and drops the id the
        // client sends, and it skips the continent rows.
        bool LoadMapAreas(std::unordered_map<uint32, std::vector<uint32>>& byZone)
        {
            std::string path = sWorld->GetDataPath() + "dbc/WorldMapArea.dbc";
            DBCFileLoader dbc;
            // ID, MapID, AreaID, AreaName, LocLeft, LocRight, LocTop, LocBottom, DisplayMapID,
            // DefaultDungeonFloor, ParentWorldMapID
            if (!dbc.Load(path.c_str(), "niisffffiii") || dbc.GetCols() < 8)
            {
                LOG_ERROR("server.loading", "mod-quest-map: can't read {}; quest givers stay off the map", path);
                return false;
            }

            for (uint32 i = 0; i < dbc.GetNumRows(); ++i)
            {
                DBCFileLoader::Record row = dbc.getRecord(i);
                MapArea area;
                area.id = row.getUInt(0);
                area.map = row.getUInt(1);
                area.zone = row.getUInt(2);
                area.left = row.getFloat(4);
                area.right = row.getFloat(5);
                area.top = row.getFloat(6);
                area.bottom = row.getFloat(7);
                // Continents and the world show no givers; a row without corners can't place one.
                if (!area.zone || area.left == area.right || area.top == area.bottom)
                    continue;
                uint32 id = area.id;
                byZone[area.zone].push_back(id);
                sAreas[id] = std::move(area);
            }
            return true;
        }

        // Adds Dalaran's floors to the maps, as areas of their own.
        void LoadDalaranFloors(std::unordered_map<uint32, std::vector<uint32>>& byZone)
        {
            std::string path = sWorld->GetDataPath() + "dbc/DungeonMap.dbc";
            DBCFileLoader dbc;
            // ID, MapID, FloorIndex, MinY, MaxY, MinX, MaxX, ParentWorldMapID
            if (!dbc.Load(path.c_str(), "niiffffi") || dbc.GetCols() < 8)
            {
                LOG_ERROR("server.loading", "mod-quest-map: can't read {}; Dalaran shows no quest givers", path);
                return;
            }

            for (uint32 i = 0; i < dbc.GetNumRows(); ++i)
            {
                DBCFileLoader::Record row = dbc.getRecord(i);
                uint32 floor = row.getUInt(2);
                if (row.getUInt(1) != MAP_NORTHREND || floor < 1 || floor > 2)
                    continue;

                MapArea area;
                area.map = MAP_NORTHREND;
                area.zone = DALARAN_ZONE;
                // World y runs right to left across a map, world x top to bottom.
                area.left = row.getFloat(4);
                area.right = row.getFloat(3);
                area.top = row.getFloat(6);
                area.bottom = row.getFloat(5);
                if (area.left == area.right || area.top == area.bottom)
                    continue;
                if (floor == 1)
                    area.minHeight = DALARAN_STREETS;
                else
                    area.maxHeight = DALARAN_STREETS;
                uint32 id = DALARAN_AREA * FLOOR_AREA_FACTOR + floor;
                area.id = id;
                sAreas[id] = std::move(area);
                byZone[DALARAN_ZONE].push_back(id);
            }
        }

        // Adds the maps the server's own files lack (QuestMapMaps.h): the starting zones and caves
        // of a client patch, and the floors of dungeons.
        void LoadExtraMaps(std::unordered_map<uint32, std::vector<uint32>>& byZone)
        {
            sCaves.clear();
            sDungeons.clear();

            // `entry` is a row with an id's corners.
            auto add = [](uint32 id, uint32 map, uint32 zone, auto const& entry) -> MapArea&
            {
                MapArea area;
                area.id = id;
                area.map = map;
                area.zone = zone;
                area.left = entry.left;
                area.right = entry.right;
                area.top = entry.top;
                area.bottom = entry.bottom;
                return sAreas[id] = std::move(area);
            };

            for (Maps::Zone const& zone : Maps::ZONES)
            {
                add(zone.id, zone.map, zone.zone, zone);
                std::vector<uint32>& ids = byZone[zone.zone];
                if (std::find(ids.begin(), ids.end(), zone.id) == ids.end())
                    ids.push_back(zone.id);
            }
            for (Maps::ZoneArea const& part : Maps::ZONE_AREAS)
                sAreas[part.id].areas.insert(part.area);

            for (Maps::Zone const& cave : Maps::CAVES)
            {
                add(cave.id, cave.map, cave.zone, cave).sifted = false;
                sCaves[cave.map].push_back(cave.id);
            }

            for (Maps::Dungeon const& dungeon : Maps::DUNGEONS)
            {
                std::vector<uint32>& ids = sDungeons[dungeon.map];
                if (dungeon.terrain)
                {
                    add(dungeon.id, dungeon.map, dungeon.zone, dungeon);
                    ids.push_back(dungeon.id);
                }
                for (Maps::Floor const& floor : Maps::FLOORS)
                {
                    uint32 id = dungeon.id * FLOOR_AREA_FACTOR + floor.floor;
                    if (floor.id != dungeon.id || std::find(ids.begin(), ids.end(), id) != ids.end())
                        continue;
                    add(id, dungeon.map, dungeon.zone, floor);
                    ids.push_back(id);
                }
                if (ids.size() > 1)
                    for (uint32 id : ids)
                        sAreas[id].sifted = false;
            }
        }

        // Whether a place is within a map's corners.
        bool Contains(MapArea const& area, float x, float y)
        {
            return y <= area.left && y >= area.right && x <= area.top && x >= area.bottom;
        }

        // The part of a building a spawn stands in, by the ids of WMOAreaTable.dbc.
        bool FindBuilding(Giver const& giver, int32& root, int32& set, int32& group)
        {
            uint32 flags = 0;
            // From a little above the floor, so that one at its very height still finds it.
            return LoadedMap(giver.map, giver.worldX, giver.worldY)->GetAreaInfo(giver.phaseMask, giver.worldX,
                giver.worldY, giver.worldZ + 1.0f, flags, set, root, group);
        }

        // The map of the cave a spawn is in, or 0.
        uint32 FindCave(Giver const& giver)
        {
            int32 root = 0, set = 0, group = 0;
            if (!FindBuilding(giver, root, set, group))
                return 0;
            for (Maps::Building const& part : Maps::CAVE_BUILDINGS)
                if (part.root == root && part.set == set && part.group == group)
                    return part.id;
            return 0;
        }

        // The map of the dungeon floor a spawn is on, chosen the way the client does, or 0.
        uint32 FindFloor(Giver const& giver)
        {
            uint32 dungeonMap = 0;
            int32 root = 0, set = 0, group = 0;
            if (FindBuilding(giver, root, set, group))
            {
                float height = std::numeric_limits<float>::lowest();
                // Of a part listed for several floors, the client takes the last.
                for (Maps::FloorGroup const& part : Maps::FLOOR_GROUPS)
                    if (part.map == giver.map && part.group == group && part.minHeight <= giver.worldZ && part.minHeight >= height)
                    {
                        height = part.minHeight;
                        dungeonMap = part.dungeonMap;
                    }
            }
            if (!dungeonMap)
                for (Maps::FloorRegion const& region : Maps::FLOOR_REGIONS)
                    if (region.map == giver.map && giver.worldX >= region.minX && giver.worldX <= region.maxX
                        && giver.worldY >= region.minY && giver.worldY <= region.maxY)
                        dungeonMap = region.dungeonMap;
            // In none of those parts, a region's floor may not reach the place: then it is on the one
            // floor that does, if there is just one, as the Lich King is.
            auto idOf = [](Maps::Floor const& floor) { return floor.id * FLOOR_AREA_FACTOR + floor.floor; };
            std::unordered_set<uint32> around;
            for (uint32 id : sDungeons[giver.map])
                if (id >= FLOOR_AREA_FACTOR && Contains(sAreas[id], giver.worldX, giver.worldY))
                    around.insert(id);
            if (dungeonMap)
                for (Maps::Floor const& floor : Maps::FLOORS)
                    if (floor.dungeonMap == dungeonMap && around.count(idOf(floor)))
                        return idOf(floor);

            for (Maps::Dungeon const& dungeon : Maps::DUNGEONS)
                if (dungeon.map == giver.map && dungeon.terrain)
                    return dungeon.id;
            return around.size() == 1 ? *around.begin() : 0;
        }

        // Adds a quest giver's pin to a map, unless it has one there or enough of them.
        bool AddPin(std::vector<Giver>& givers, Giver&& giver)
        {
            uint32 same = 0;
            for (Giver& other : givers)
            {
                if (other.entry != giver.entry || other.object != giver.object)
                    continue;
                ++same;
                if (std::abs(int32(other.x) - int32(giver.x)) < SAME_PLACE * 10000.0f
                    && std::abs(int32(other.y) - int32(giver.y)) < SAME_PLACE * 10000.0f
                    && other.phaseMask == giver.phaseMask && other.events == giver.events)
                {
                    other.spawnMask |= giver.spawnMask;
                    return false;
                }
            }
            if (same >= sConfig.maxPinsPerGiver)
                return false;
            givers.push_back(std::move(giver));
            return true;
        }

        // Leaves only what is really in a cave or on a dungeon's floor in its lists. Done when the
        // map is first asked for, as it takes the terrain and buildings around each spawn.
        void Sift(MapArea& area)
        {
            if (area.sifted)
                return;
            area.sifted = true;

            bool dungeon = sDungeons.count(area.map) != 0;
            auto elsewhere = [&](Giver const& giver) { return (dungeon ? FindFloor(giver) : FindCave(giver)) != area.id; };
            std::vector<Giver> givers;
            for (Giver& giver : area.givers)
                if (!elsewhere(giver))
                    AddPin(givers, std::move(giver));
            area.givers = std::move(givers);
            std::erase_if(area.chests, [&](Chest const& chest) { return elsewhere(chest.place); });
            std::erase_if(area.rares, [&](Rare const& rare) { return elsewhere(rare.place); });
            std::erase_if(area.bosses, [&](Rare const& boss) { return elsewhere(boss.place); });
        }

        // Every creature a spawn can come out as, its own entry first.
        void SpawnEntries(CreatureData const& data, std::vector<uint32>& entries)
        {
            entries.assign(1, data.id);
            if (SpawnEntryList const* choices = sObjectMgr->GetSpawnEntries(SPAWN_TYPE_CREATURE, data.spawnId))
                for (SpawnEntryChoice const& choice : *choices)
                    if (choice.entry != data.id)
                        entries.push_back(choice.entry);
        }

        // Whether a creature is one of the bosses the core has no encounter for.
        bool IsUnlistedBoss(uint32 map, uint32 entry)
        {
            return std::any_of(std::begin(Maps::UNLISTED_BOSSES), std::end(Maps::UNLISTED_BOSSES),
                [&](Maps::UnlistedBoss const& boss) { return boss.map == map && boss.entry == entry; });
        }

        // Tells the versions of a boss apart: creatures of one name in one dungeon, the lowest level first.
        void FindBossVersions()
        {
            std::map<std::pair<uint32, std::string>, std::set<std::pair<uint32, uint32>>> versions; // level and entry
            auto each = [&](auto const& visit)
            {
                for (auto& [id, area] : sAreas)
                    for (Rare& boss : area.bosses)
                        if (CreatureTemplate const* creature = boss.script ? nullptr : sObjectMgr->GetCreatureTemplate(boss.place.entry))
                            visit(boss, versions[{ area.map, creature->Name }], creature->maxlevel);
            };
            each([](Rare& boss, auto& found, uint32 level) { found.insert({ level, boss.place.entry }); });
            each([](Rare& boss, auto& found, uint32)
            {
                if (found.size() > 1)
                    boss.version = found.begin()->second == boss.place.entry ? -1 : 1;
            });
        }

        // The creatures quest objectives count, where they spawn, and which of them move about:
        // walk a path (their own, a SmartAI one or their formation leader's), wander far, or are
        // picked from several spawn points by a pool; and that are in no more than
        // QuestMap.MovingTargetMaxPlaces places at once. Zones not saved yet are worked out when
        // first asked for, so this adds nothing to a first start.
        void BuildTargets(std::unordered_map<uint32, Place> const& savedZones,
            std::unordered_map<uint32, std::vector<int16>> const& events)
        {
            sTargets.clear();
            sMovingEntries.clear();
            sCreditSources.clear();
            sItemDroppers.clear();

            std::unordered_set<uint32> wanted;      // creatures objectives ask for
            std::unordered_set<uint32> wantedItems; // items objectives ask for
            for (auto const& [questId, quest] : sObjectMgr->GetQuestTemplates())
            {
                for (int32 npc : quest->RequiredNpcOrGo)
                    if (npc > 0)
                        wanted.insert(uint32(npc));
                for (uint32 item : quest->RequiredItemId)
                    if (item)
                        wantedItems.insert(item);
            }

            std::unordered_set<uint32> targets; // every creature that counts for or drops something
            std::unordered_map<uint32, std::vector<uint32>> byLoot; // creature_template.lootid -> creatures
            for (auto const& [entry, creature] : *sObjectMgr->GetCreatureTemplates())
            {
                if (wanted.count(entry))
                {
                    sCreditSources[entry].push_back(entry);
                    targets.insert(entry);
                }
                for (uint32 credit : creature.KillCredit)
                    if (credit && credit != entry && wanted.count(credit))
                    {
                        sCreditSources[credit].push_back(entry);
                        targets.insert(entry);
                    }
                if (creature.lootid)
                    byLoot[creature.lootid].push_back(entry);
            }

            // Asked in parts: there are a few thousand objective items.
            std::vector<uint32> items(wantedItems.begin(), wantedItems.end());
            for (std::size_t from = 0; from < items.size(); from += 500)
            {
                std::string list;
                for (std::size_t i = from; i < std::min(items.size(), from + 500); ++i)
                    list += (list.empty() ? "" : ",") + std::to_string(items[i]);
                if (QueryResult result = WorldDatabase.Query("SELECT DISTINCT CAST(Entry AS UNSIGNED), CAST(Item AS UNSIGNED) "
                    "FROM creature_loot_template WHERE Reference = 0 AND Item IN ({})", list))
                    do
                    {
                        Field* fields = result->Fetch();
                        auto creatures = byLoot.find(uint32(fields[0].Get<uint64>()));
                        if (creatures == byLoot.end())
                            continue;
                        std::vector<uint32>& droppers = sItemDroppers[uint32(fields[1].Get<uint64>())];
                        for (uint32 entry : creatures->second)
                        {
                            droppers.push_back(entry);
                            targets.insert(entry);
                        }
                    } while (result->NextRow());
            }

            // SmartAI that sets a creature walking a path: SMART_ACTION_START_CLOSEST_WAYPOINT (113),
            // SMART_ACTION_WAYPOINT_START (232) and SMART_ACTION_WAYPOINT_DATA_RANDOM (233).
            // entryorguid is the creature's entry, or minus its spawn id.
            std::unordered_set<int64> smartPaths;
            if (QueryResult result = WorldDatabase.Query("SELECT DISTINCT CAST(entryorguid AS SIGNED) FROM smart_scripts "
                "WHERE source_type = 0 AND action_type IN (113, 232, 233)"))
                do
                {
                    smartPaths.insert(result->Fetch()[0].Get<int64>());
                } while (result->NextRow());

            std::unordered_set<ObjectGuid::LowType> movingSpawns;
            std::size_t spawns = 0;
            // The places each creature can be at once: its spawns, a spawn pool counted once.
            std::unordered_map<uint32, uint32> places;
            std::unordered_map<uint32, std::unordered_set<uint32>> pools;
            std::vector<uint32> spawnEntries;
            for (auto const& [spawnId, data] : sObjectMgr->GetAllCreatureData())
            {
                MapEntry const* map = sMapStore.LookupEntry(data.mapid);
                if (!map || map->Instanceable())
                    continue;

                CreatureAddon const* addon = sObjectMgr->GetCreatureAddon(spawnId);
                uint32 pool = sPoolMgr->IsPartOfAPool<Creature>(spawnId);
                bool pooled = pool != 0;
                bool moving = data.movementType == WAYPOINT_MOTION_TYPE || (addon && addon->path_id)
                    || (data.movementType == RANDOM_MOTION_TYPE && data.wander_distance >= MOVING_WANDER)
                    || pooled || smartPaths.count(-int64(spawnId));

                auto saved = savedZones.find(spawnId);
                auto event = events.find(spawnId);
                SpawnEntries(data, spawnEntries);
                for (uint32 entry : spawnEntries)
                {
                    CreatureTemplate const* creature = entry && targets.count(entry) ? sObjectMgr->GetCreatureTemplate(entry) : nullptr;
                    if (!creature)
                        continue;

                    Target target;
                    target.place.entry = entry;
                    target.place.map = data.mapid;
                    target.place.phaseMask = data.phaseMask;
                    if (event != events.end())
                        target.place.events = event->second;
                    SetProgressionGate(target.place, data.ScriptId ? data.ScriptId : creature->ScriptID);
                    if (saved != savedZones.end())
                    {
                        target.place.zone = saved->second.zone;
                        target.located = true;
                    }
                    target.spawn = spawnId;
                    target.x = data.posX;
                    target.y = data.posY;
                    target.z = data.posZ;
                    target.pooled = pooled;
                    sTargets[entry].push_back(std::move(target));
                    ++spawns;
                    if (!pooled || pools[entry].insert(pool).second)
                        ++places[entry];

                    CreatureAddon const* templateAddon = sObjectMgr->GetCreatureTemplateAddon(entry);
                    if (moving || (templateAddon && templateAddon->path_id) || smartPaths.count(int64(entry)))
                    {
                        sMovingEntries.insert(entry);
                        movingSpawns.insert(spawnId);
                    }
                }
            }

            // A formation's members walk their leader's path.
            for (auto const& [member, info] : sFormationMgr->CreatureGroupMap)
            {
                if (member == info.leaderGUID || !movingSpawns.count(info.leaderGUID))
                    continue;
                if (CreatureData const* data = sObjectMgr->GetCreatureData(member))
                {
                    SpawnEntries(*data, spawnEntries);
                    for (uint32 entry : spawnEntries)
                        if (entry && sTargets.count(entry))
                            sMovingEntries.insert(entry);
                }
            }

            // Only creatures that are in a few places: one of many in a camp or along a road is
            // covered by the quest's own area on the map.
            for (auto itr = sMovingEntries.begin(); itr != sMovingEntries.end();)
            {
                if (places[*itr] > sConfig.movingTargetMaxPlaces)
                    itr = sMovingEntries.erase(itr);
                else
                    ++itr;
            }

            LOG_INFO("server.loading", ">> mod-quest-map: {} quest target creatures with {} spawns; {} of them move about "
                "in up to {} places", sTargets.size(), spawns, sMovingEntries.size(), sConfig.movingTargetMaxPlaces);
        }

        void Build()
        {
            sAreas.clear();
            sZoneAreas.clear();
            std::unordered_map<uint32, std::vector<uint32>> byZone;
            if (!LoadMapAreas(byZone))
                return;
            // Quest targets are placed on zone maps only: TomTom has no floors.
            sZoneAreas = byZone;
            LoadDalaranFloors(byZone);
            LoadExtraMaps(byZone);

            std::unordered_set<uint32> creatures;
            for (auto const& relation : *sObjectMgr->GetCreatureQuestRelationMap())
                creatures.insert(relation.first);
            std::unordered_set<uint32> objects;
            for (auto const& relation : *sObjectMgr->GetGOQuestRelationMap())
                objects.insert(relation.first);
            LoadEventGivers(creatures, "game_event_creature_quest");
            LoadEventGivers(objects, "game_event_gameobject_quest");
            LoadEventQuests();
            LoadItemQuests();
            LoadTreasures();

            std::unordered_map<uint32, Place> savedCreatures;
            std::unordered_map<uint32, Place> savedObjects;
            LoadSavedZones(savedCreatures, "creature");
            LoadSavedZones(savedObjects, "gameobject");
            std::unordered_map<uint32, std::vector<int16>> creatureEvents;
            std::unordered_map<uint32, std::vector<int16>> objectEvents;
            LoadEvents(creatureEvents, "game_event_creature");
            LoadEvents(objectEvents, "game_event_gameobject");

            WorldDatabaseTransaction trans = WorldDatabase.BeginTransaction();
            uint32 computed = 0;
            uint32 pins = 0;
            uint32 chests = 0;
            uint32 bosses = 0;
            uint32 rares = 0;

            // entries: the giver entries the spawn can be, with their scripts. A treasure chest
            // (chest = its spawn id) is placed the same way, but every one of its spawns is kept.
            auto place = [&](SpawnData const& data, std::vector<std::pair<uint32, uint32>> const& entries, bool object,
                std::unordered_map<uint32, Place>& saved, std::unordered_map<uint32, std::vector<int16>> const& events,
                char const* table, ObjectGuid::LowType chest, std::vector<Rare> MapArea::* creatureList = nullptr,
                Maps::ScriptBoss const* script = nullptr)
            {
                // The maps to try: those of the spawn's zone and of its map's caves, or its dungeon's.
                std::vector<uint32> areas;
                uint32 area = 0;
                MapEntry const* map = sMapStore.LookupEntry(data.mapid);
                if (!map)
                    return;
                if (map->Instanceable())
                {
                    auto floors = sDungeons.find(data.mapid);
                    if (floors == sDungeons.end())
                        return;
                    areas = floors->second;
                }
                else
                {
                    uint32 zone = 0;
                    auto itr = saved.find(data.spawnId);
                    if (itr != saved.end())
                    {
                        zone = itr->second.zone;
                        area = itr->second.area;
                    }
                    else
                    {
                        Place found = FindPlace(data.phaseMask, data.mapid, data.posX, data.posY, data.posZ);
                        zone = found.zone;
                        area = found.area;
                        // A first start may load a lot of terrain here, before the world loop runs:
                        // keep the freeze detector (MaxCoreStuckTime) from taking it for a hang.
                        if (++computed % 200 == 0)
                            ++World::m_worldLoopCounter;
                        if (sConfig.saveZoneData && zone)
                            trans->Append("UPDATE {} SET zoneId = {}, areaId = {} WHERE guid = {}", table, zone, area, data.spawnId);
                        // A spawn placed twice (a quest giver that is also a rare or a chest) is
                        // worked out and saved once.
                        saved[data.spawnId] = found;
                    }

                    if (auto zones = byZone.find(zone); zones != byZone.end())
                        areas = zones->second;
                    if (auto caves = sCaves.find(data.mapid); caves != sCaves.end())
                        areas.insert(areas.end(), caves->second.begin(), caves->second.end());
                }

                auto event = events.find(data.spawnId);
                for (uint32 id : areas)
                {
                    for (auto const& [entry, scriptId] : entries)
                    {
                        MapArea& target = sAreas[id];
                        if (target.map != data.mapid || data.posZ < target.minHeight || data.posZ >= target.maxHeight
                            || (!target.areas.empty() && !target.areas.count(area)))
                            continue;

                        // World y runs right to left across a map, world x top to bottom.
                        float x = (data.posY - target.left) / (target.right - target.left);
                        float y = (data.posX - target.top) / (target.bottom - target.top);
                        if (!(x >= 0.0f && x <= 1.0f && y >= 0.0f && y <= 1.0f))
                            continue;

                        Giver giver;
                        giver.entry = entry;
                        giver.object = object;
                        giver.map = data.mapid;
                        giver.zone = target.zone;
                        giver.x = uint16(std::lround(x * 10000.0f));
                        giver.y = uint16(std::lround(y * 10000.0f));
                        giver.phaseMask = data.phaseMask;
                        giver.spawnMask = data.spawnMask;
                        giver.worldX = data.posX;
                        giver.worldY = data.posY;
                        giver.worldZ = data.posZ;
                        if (event != events.end())
                            giver.events = event->second;
                        SetProgressionGate(giver, scriptId);
                        if (creatureList)
                        {
                            (target.*creatureList).push_back({ std::move(giver), data.spawnId,
                                sPoolMgr->IsPartOfAPool<Creature>(data.spawnId) != 0, script });
                            ++(creatureList == &MapArea::rares ? rares : bosses);
                            continue;
                        }
                        if (chest)
                        {
                            target.chests.push_back({ std::move(giver), chest, sPoolMgr->IsPartOfAPool<GameObject>(chest) });
                            ++chests;
                            continue;
                        }

                        // A map still to be sifted keeps them all for now.
                        if (!target.sifted)
                            target.givers.push_back(std::move(giver));
                        else if (AddPin(target.givers, std::move(giver)))
                            ++pins;
                    }
                }
            };

            // The dungeon creatures with several up at once, by map and entry: not a rare or a boss
            // then, whatever the database calls them, but a boss's guards or a part of its script.
            std::map<std::pair<uint32, uint32>, uint32> difficulties;
            std::set<std::pair<uint32, uint32>> several;
            for (auto const& [spawnId, data] : sObjectMgr->GetAllCreatureData())
            {
                if (!sDungeons.count(data.mapid) || sPoolMgr->IsPartOfAPool<Creature>(data.spawnId))
                    continue;
                uint32& seen = difficulties[{ data.mapid, data.id }];
                if (seen & data.spawnMask)
                    several.insert({ data.mapid, data.id });
                seen |= data.spawnMask;
            }

            std::set<std::pair<uint32, uint32>> placedBosses; // by map and entry
            std::vector<std::pair<uint32, uint32>> entries;
            std::vector<uint32> spawnEntries;
            for (auto const& [spawnId, data] : sObjectMgr->GetAllCreatureData())
            {
                // A spawn_entry spawn is one of several creatures, picked when it spawns: each
                // that gives quests gets a pin.
                SpawnEntries(data, spawnEntries);
                entries.clear();
                for (uint32 entry : spawnEntries)
                {
                    if (!entry || !creatures.count(entry)
                        || std::any_of(entries.begin(), entries.end(), [&](auto const& e) { return e.first == entry; }))
                        continue;
                    if (CreatureTemplate const* creature = sObjectMgr->GetCreatureTemplate(entry))
                        entries.emplace_back(entry, data.ScriptId ? data.ScriptId : creature->ScriptID);
                }
                if (!entries.empty())
                    place(data, entries, false, savedCreatures, creatureEvents, "creature", 0);

                // The rares among them, every place kept. Spawns only a game event brings out
                // are left out, as the addon's own list leaves them out.
                entries.clear();
                for (uint32 entry : spawnEntries)
                {
                    CreatureTemplate const* creature = entry ? sObjectMgr->GetCreatureTemplate(entry) : nullptr;
                    if (!creature || (creature->rank != RANK_RARE_ELITE && creature->rank != RANK_RARE)
                        || several.count({ data.mapid, entry })
                        || std::any_of(entries.begin(), entries.end(), [&](auto const& e) { return e.first == entry; }))
                        continue;
                    entries.emplace_back(entry, data.ScriptId ? data.ScriptId : creature->ScriptID);
                }
                if (!entries.empty())
                {
                    auto event = creatureEvents.find(data.spawnId);
                    bool eventOnly = event != creatureEvents.end()
                        && std::any_of(event->second.begin(), event->second.end(), [](int16 e) { return e > 0; });
                    if (!eventOnly)
                        place(data, entries, false, savedCreatures, creatureEvents, "creature", 0, &MapArea::rares);
                }

                // The bosses, by the core's list of dungeon encounters and ours of those it lacks. A few
                // are rares as well.
                CreatureTemplate const* creature = sDungeons.count(data.mapid) ? sObjectMgr->GetCreatureTemplate(data.id) : nullptr;
                if (creature && (creature->HasFlagsExtra(CREATURE_FLAG_EXTRA_DUNGEON_BOSS) || IsUnlistedBoss(data.mapid, data.id))
                    && !several.count({ data.mapid, data.id }))
                {
                    entries.assign(1, { data.id, data.ScriptId ? data.ScriptId : creature->ScriptID });
                    SpawnData met = data;
                    // One its script brings into the normal phase later is still ahead.
                    if (!(met.phaseMask & PHASEMASK_NORMAL))
                        met.phaseMask = PHASEMASK_ANYWHERE;
                    for (Maps::BossPlace const& boss : Maps::BOSS_PLACES)
                        if (boss.entry == data.id && boss.map == data.mapid)
                        {
                            met.posX = boss.x;
                            met.posY = boss.y;
                            met.posZ = boss.z;
                        }
                    place(met, entries, false, savedCreatures, creatureEvents, "creature", 0, &MapArea::bosses);
                    placedBosses.insert({ data.mapid, data.id });
                }
            }

            // Those only a script brings out, unless this world has them spawned.
            for (Maps::ScriptBoss const& boss : Maps::SCRIPT_BOSSES)
            {
                if (placedBosses.count({ boss.map, boss.entry }) || placedBosses.count({ boss.map, boss.credit })
                    || !sObjectMgr->GetCreatureTemplate(boss.entry))
                    continue;
                CreatureData met;
                met.spawnId = 0;
                met.id = boss.entry;
                met.mapid = boss.map;
                met.phaseMask = PHASEMASK_ANYWHERE;
                met.spawnMask = std::numeric_limits<uint8>::max(); // its encounter tells the difficulties
                met.posX = boss.x;
                met.posY = boss.y;
                met.posZ = boss.z;
                entries.assign(1, { boss.entry, 0 });
                place(met, entries, false, savedCreatures, creatureEvents, "creature", 0, &MapArea::bosses, &boss);
            }
            FindBossVersions();

            for (auto const& [spawnId, data] : sObjectMgr->GetAllGOData())
            {
                bool giver = objects.count(data.id) != 0;
                // A negative respawn time is a chest only a script brings out.
                bool chest = data.spawntimesecs >= 0 && sTreasures.count(data.id) != 0;
                if (!giver && !chest)
                    continue;
                GameObjectTemplate const* object = sObjectMgr->GetGameObjectTemplate(data.id);
                if (!object)
                    continue;
                entries.assign(1, { data.id, data.ScriptId ? data.ScriptId : object->ScriptId });
                if (giver)
                    place(data, entries, true, savedObjects, objectEvents, "gameobject", 0);
                if (chest)
                    place(data, entries, true, savedObjects, objectEvents, "gameobject", spawnId);
            }

            if (trans->GetSize())
                WorldDatabase.CommitTransaction(trans);

            BuildTargets(savedCreatures, creatureEvents);

            LOG_INFO("server.loading", ">> mod-quest-map: {} quest giver pins, {} treasure chest places, {} rare places and {} bosses on {} zone maps; "
                "worked out {} zones", pins, chests, rares, bosses, sAreas.size(), computed);
        }

        // ---- who sees what ---------------------------------------------------------------------

        // mod-individual-progression's state (0-18), or 18 when it isn't running or doesn't apply.
        uint8 ProgressionState(Player* player)
        {
            if (!sConfig.progressionEnabled || player->IsGameMaster())
                return IP_STATE_MAX;

            uint8 state = 0;
            for (uint8 i = 1; i <= IP_STATE_MAX; ++i)
                if (player->GetQuestStatus(IP_PROGRESSION_QUEST_BASE + i) == QUEST_STATUS_REWARDED)
                    state = i;
            return state;
        }

        struct Viewer
        {
            Player* player = nullptr;
            FactionTemplateEntry const* faction = nullptr;
            uint8 progression = IP_STATE_MAX;
            uint32 phaseMask = PHASEMASK_NORMAL;
            bool everything = false;
        };

        // The progression state that opens the continent or expansion a spawn is in; 0 = always open.
        uint8 RegionState(Giver const& giver)
        {
            if (giver.map == MAP_OUTLAND)
            {
                if (std::find(ZONES_OPEN_ON_OUTLAND_MAP.begin(), ZONES_OPEN_ON_OUTLAND_MAP.end(), giver.zone) != ZONES_OPEN_ON_OUTLAND_MAP.end())
                    return 0;
                return giver.zone == ZONE_ISLE_OF_QUEL_DANAS ? IP_STATE_QUEL_DANAS : IP_STATE_TBC;
            }

            // A Northrend raid to the client, but mod-individual-progression opens its level 60 version in Classic.
            if (giver.map == MAP_NAXXRAMAS)
                return 0;

            MapEntry const* map = sMapStore.LookupEntry(giver.map);
            uint32 expansion = map ? map->Expansion() : 0;
            if (expansion >= 2)
                return IP_STATE_WOTLK;
            if (expansion == 1)
                return IP_STATE_TBC;
            return 0;
        }

        bool Shows(Viewer const& viewer, Giver const& giver)
        {
            if (!(giver.phaseMask & viewer.phaseMask))
                return false;
            if (!giver.events.empty())
            {
                // Out while any event it's listed under runs; gone while any it leaves for runs.
                bool any = false, needs = false;
                for (int16 event : giver.events)
                {
                    if (event < 0 && sGameEventMgr->IsActiveEvent(uint16(-event)))
                        return false;
                    if (event > 0)
                    {
                        needs = true;
                        any = any || sGameEventMgr->IsActiveEvent(uint16(event));
                    }
                }
                if (needs && !any)
                    return false;
            }
            if (viewer.everything)
                return true;
            if (sConfig.progressionEnabled
                && (viewer.progression < giver.ipFrom || (giver.ipBefore && viewer.progression >= giver.ipBefore)))
                return false;
            if (sConfig.hideLockedContinents && sConfig.progressionEnabled)
            {
                if (giver.map == MAP_EBON_HOLD)
                    return viewer.player->getClass() == CLASS_DEATH_KNIGHT;
                if (viewer.progression < RegionState(giver))
                    return false;
            }
            return true;
        }

        // The phase a player sees a map in: their own where they stand; anywhere else, the normal one.
        uint32 PhaseOn(Player* player, MapArea const& area)
        {
            bool there = sDungeons.count(area.map) ? player->GetMapId() == area.map : player->GetZoneId() == area.zone;
            return there ? player->GetPhaseMask() : PHASEMASK_NORMAL;
        }

        // Whether a spawn is one of the difficulty of the player's instance. True outside of one.
        bool InDifficulty(Player* player, Giver const& giver)
        {
            Map* map = player->GetMap();
            return !map || !map->Instanceable() || map->GetId() != giver.map || (giver.spawnMask & (1 << map->GetSpawnMode()));
        }

        // Whether the player's progression has opened the map's continent. Checked before a map is
        // created to answer, so that browsing a locked continent's map doesn't create it.
        bool MapShown(Viewer const& viewer, MapArea const& area)
        {
            Giver place; // stands for the map as a whole
            place.map = area.map;
            place.zone = area.zone;
            place.phaseMask = viewer.phaseMask;
            return Shows(viewer, place);
        }

        // The map that tells what is up on a zone map now, or null when there is nothing to tell: its
        // continent isn't open yet, or it is a dungeon the player isn't in.
        Map* LiveMap(Viewer const& viewer, MapArea& area)
        {
            if (!MapShown(viewer, area))
                return nullptr;
            Map* map = nullptr;
            if (!sDungeons.count(area.map))
                map = sMapMgr->CreateBaseMap(area.map);
            else if (viewer.player->GetMapId() == area.map)
                map = viewer.player->GetMap();
            if (map)
                Sift(area);
            return map;
        }

        bool IsFriendly(Viewer const& viewer, uint32 factionTemplate)
        {
            if (viewer.everything || !viewer.faction)
                return true;
            FactionTemplateEntry const* faction = sFactionTemplateStore.LookupEntry(factionTemplate);
            if (!faction)
                return true;
            if (faction->IsHostileTo(*viewer.faction))
                return false;
            return viewer.player->GetReputationRank(faction->faction) > REP_HOSTILE;
        }

        // A quest the giver shows a "!" for (Player::GetQuestDialogStatus), less the giver's own
        // script, which needs the creature in the world.
        bool Offers(Player* player, Quest const* quest)
        {
            if (player->GetQuestStatus(quest->GetQuestId()) != QUEST_STATUS_NONE)
                return false;
            ConditionList conditions = sConditionMgr->GetConditionsForNotGroupedEntry(CONDITION_SOURCE_TYPE_QUEST_AVAILABLE, quest->GetQuestId());
            if (!sConditionMgr->IsObjectMeetToConditions(player, conditions))
                return false;
            return player->CanSeeStartQuest(quest) && player->SatisfyQuestLevel(quest, false);
        }

        uint32 QuestFlagsFor(Player* player, Quest const* quest, bool object)
        {
            uint32 flags = 0;
            // Weekly and monthly quests get the yellow "!" in the core.
            if (quest->IsRepeatable() && !quest->IsWeekly() && !quest->IsMonthly())
                flags |= QUEST_REPEATABLE;
            if (player->GetLevel() > uint32(player->GetQuestLevel(quest)) + sWorld->getIntConfig(CONFIG_QUEST_LOW_LEVEL_HIDE_DIFF))
                flags |= QUEST_TRIVIAL;
            if (quest->IsDaily())
                flags |= QUEST_DAILY;
            if (quest->IsWeekly())
                flags |= QUEST_WEEKLY;
            if (quest->IsMonthly())
                flags |= QUEST_MONTHLY;
            if (quest->IsSeasonal() || sEventQuests.count(quest->GetQuestId()))
                flags |= QUEST_EVENT;
            if (quest->IsPVPQuest())
                flags |= QUEST_PVP;
            if (object)
                flags |= QUEST_OBJECT;
            return flags;
        }

        // ---- requests --------------------------------------------------------------------------

        void HandleHello(Player* player, std::string const& req)
        {
            Send(player, Acore::StringFormat("HI:{}:{}:{}", req, PROTOCOL_VERSION, uint32(HELLO_GIVERS | HELLO_ITEMS | HELLO_TREASURES | HELLO_RARES | HELLO_OBJECTIVES | HELLO_BOSSES)));
        }

        void HandleArea(Player* player, std::string const& req, std::vector<std::string_view> const& args)
        {
            uint32 id = 0;
            if (args.size() < 3 || !ParseUInt(args[2], id))
            {
                SendError(player, req, "bad");
                return;
            }

            auto itr = sAreas.find(id);
            if (itr == sAreas.end())
            {
                Send(player, Acore::StringFormat("AR:{}:{}:0", req, id));
                Send(player, "AE:" + req);
                return;
            }
            MapArea& area = itr->second;

            Viewer viewer;
            viewer.player = player;
            viewer.faction = player->GetFactionTemplateEntry();
            viewer.everything = player->IsGameMaster();
            viewer.progression = ProgressionState(player);
            viewer.phaseMask = PhaseOn(player, area);
            if (!MapShown(viewer, area))
            {
                Send(player, Acore::StringFormat("AR:{}:{}:0", req, id));
                Send(player, "AE:" + req);
                return;
            }
            Sift(area);

            int locale = player->GetSession()->GetSessionDbLocaleIndex();
            std::size_t const budget = MAX_PAYLOAD - std::string("AD:" + req).size() - 1;
            std::vector<std::string> rows;
            uint32 count = 0;
            for (Giver const& giver : area.givers)
            {
                if (count >= MAX_GIVERS)
                    break;
                if (!Shows(viewer, giver) || !InDifficulty(player, giver))
                    continue;

                std::string name;
                QuestRelationBounds quests;
                if (giver.object)
                {
                    GameObjectTemplate const* object = sObjectMgr->GetGameObjectTemplate(giver.entry);
                    if (!object)
                        continue;
                    name = object->name;
                    if (GameObjectLocale const* names = sObjectMgr->GetGameObjectLocale(giver.entry))
                        ObjectMgr::GetLocaleString(names->Name, locale, name);
                    quests = sObjectMgr->GetGOQuestRelationBounds(giver.entry);
                }
                else
                {
                    CreatureTemplate const* creature = sObjectMgr->GetCreatureTemplate(giver.entry);
                    if (!creature || !IsFriendly(viewer, creature->faction))
                        continue;
                    name = creature->Name;
                    if (CreatureLocale const* names = sObjectMgr->GetCreatureLocale(giver.entry))
                        ObjectMgr::GetLocaleString(names->Name, locale, name);
                    quests = sObjectMgr->GetCreatureQuestRelationBounds(giver.entry);
                }

                std::vector<std::string> offered;
                for (auto quest = quests.first; quest != quests.second; ++quest)
                {
                    Quest const* info = sObjectMgr->GetQuestTemplate(quest->second);
                    if (!info || !Offers(player, info))
                        continue;
                    std::string title = info->GetTitle();
                    if (QuestLocale const* titles = sObjectMgr->GetQuestLocale(info->GetQuestId()))
                        ObjectMgr::GetLocaleString(titles->Title, locale, title);
                    offered.push_back(Fit(Acore::StringFormat("Q,{},{},{},{},", count, info->GetQuestId(),
                        player->GetQuestLevel(info), QuestFlagsFor(player, info, giver.object)), title, budget));
                }
                if (offered.empty())
                    continue;

                rows.push_back(Fit(Acore::StringFormat("G,{},{},{},", count, giver.x, giver.y), name, budget));
                rows.insert(rows.end(), offered.begin(), offered.end());
                ++count;
            }

            Send(player, Acore::StringFormat("AR:{}:{}:{}", req, id, count));
            SendRows(player, "AD:" + req, rows);
            Send(player, "AE:" + req);
        }

        // Of the quests asked about, those started by an item that the player can take now and holds
        // no item of. A map the player can't see yet gets none.
        void HandleItems(Player* player, std::string const& req, std::vector<std::string_view> const& args)
        {
            uint32 id = 0;
            if (args.size() < 3 || !ParseUInt(args[2], id))
            {
                SendError(player, req, "bad");
                return;
            }

            std::vector<std::string> rows;
            auto itr = sAreas.find(id);
            if (itr != sAreas.end() && args.size() >= 4)
            {
                Viewer viewer;
                viewer.player = player;
                viewer.everything = player->IsGameMaster();
                viewer.progression = ProgressionState(player);

                if (MapShown(viewer, itr->second))
                {
                    int locale = player->GetSession()->GetSessionDbLocaleIndex();
                    std::size_t const budget = MAX_PAYLOAD - std::string("ID:" + req).size() - 1;
                    std::unordered_set<uint32> asked;
                    for (std::string_view text : Split(args[3], ','))
                    {
                        uint32 questId = 0;
                        if (asked.size() >= MAX_ITEM_QUESTS)
                            break;
                        if (!ParseUInt(text, questId) || !asked.insert(questId).second)
                            continue;
                        auto items = sItemQuests.find(questId);
                        if (items == sItemQuests.end())
                            continue;
                        Quest const* quest = sObjectMgr->GetQuestTemplate(questId);
                        if (!quest || !Offers(player, quest)
                            || std::any_of(items->second.begin(), items->second.end(),
                                [&](uint32 item) { return player->HasItemCount(item, 1, true); }))
                            continue;
                        std::string title = quest->GetTitle();
                        if (QuestLocale const* titles = sObjectMgr->GetQuestLocale(quest->GetQuestId()))
                            ObjectMgr::GetLocaleString(titles->Title, locale, title);
                        rows.push_back(Fit(Acore::StringFormat("I,{},{},{},", quest->GetQuestId(),
                            player->GetQuestLevel(quest), QuestFlagsFor(player, quest, false)), title, budget));
                    }
                }
            }

            Send(player, Acore::StringFormat("IR:{}:{}:{}", req, id, rows.size()));
            SendRows(player, "ID:" + req, rows);
            Send(player, "IE:" + req);
        }

        // Whether a chest is there to be opened: picked by its spawn pool, and not looted and
        // waiting to respawn. Holds where no player is near and the object isn't loaded.
        bool IsUp(Map* map, Chest const& chest, time_t now)
        {
            // First, as it rules out most places for the price of one lookup.
            if (chest.pool && !map->GetPoolData().IsSpawnedObject<GameObject>(chest.spawn))
                return false;

            auto const& loaded = map->GetGameObjectBySpawnIdStore();
            auto object = loaded.find(chest.spawn);
            if (object != loaded.end())
                return object->second->isSpawned();

            return map->GetGORespawnTime(chest.spawn) <= now;
        }

        // The treasure chests that are up on a map right now.
        void HandleTreasures(Player* player, std::string const& req, std::vector<std::string_view> const& args)
        {
            uint32 id = 0;
            if (args.size() < 3 || !ParseUInt(args[2], id))
            {
                SendError(player, req, "bad");
                return;
            }

            std::vector<std::string> rows;
            uint32 count = 0;
            auto itr = sAreas.find(id);
            if (itr != sAreas.end() && !itr->second.chests.empty())
            {
                MapArea& area = itr->second;
                Viewer viewer;
                viewer.player = player;
                viewer.everything = player->IsGameMaster();
                viewer.progression = ProgressionState(player);
                viewer.phaseMask = PhaseOn(player, area);

                // A continent nobody has been to yet is created here, which spawns its pools.
                Map* map = LiveMap(viewer, area);
                if (map)
                {
                    int locale = player->GetSession()->GetSessionDbLocaleIndex();
                    std::size_t const budget = MAX_PAYLOAD - std::string("TD:" + req).size() - 1;
                    time_t const now = GameTime::GetGameTime().count();
                    std::unordered_set<uint32> named; // kinds of chest already described
                    for (Chest const& chest : area.chests)
                    {
                        if (!InDifficulty(player, chest.place) || !IsUp(map, chest, now) || !Shows(viewer, chest.place))
                            continue;

                        uint32 entry = chest.place.entry;
                        if (!named.count(entry))
                        {
                            GameObjectTemplate const* object = sObjectMgr->GetGameObjectTemplate(entry);
                            if (!object)
                                continue;
                            named.insert(entry);
                            std::string name = object->name;
                            if (GameObjectLocale const* names = sObjectMgr->GetGameObjectLocale(entry))
                                ObjectMgr::GetLocaleString(names->Name, locale, name);

                            Treasure const& treasure = sTreasures.at(entry);
                            std::string key;
                            if (ItemTemplate const* item = treasure.key ? sObjectMgr->GetItemTemplate(treasure.key) : nullptr)
                            {
                                key = item->Name1;
                                if (ItemLocale const* names = sObjectMgr->GetItemLocale(item->ItemId))
                                    ObjectMgr::GetLocaleString(names->Name, locale, key);
                            }
                            rows.push_back(Fit(Acore::StringFormat("N,{},{},{},", entry, treasure.skill, Escape(key)),
                                name, budget));
                        }
                        rows.push_back(Acore::StringFormat("C,{},{},{}", entry, chest.place.x, chest.place.y));
                        if (++count >= MAX_CHESTS)
                            break;
                    }
                }
            }

            Send(player, Acore::StringFormat("TR:{}:{}:{}", req, id, count));
            SendRows(player, "TD:" + req, rows);
            Send(player, "TE:" + req);
        }

        // Whether a rare is there to be fought: picked by its spawn pool, and not killed and
        // waiting to respawn. Holds where no player is near and the creature isn't loaded.
        // Whether a creature is about to be taken out of the world. Most dungeon rares are only
        // there in some of the runs: their script decides as the instance is made, but the ones
        // that aren't leave no sooner than a player comes near.
        bool IsLeaving(Creature const* creature)
        {
            struct Events : EventProcessor
            {
                static EventList const& Of(EventProcessor const& processor) { return processor.*(&Events::m_events); }
            };
            for (auto const& [time, event] : Events::Of(creature->m_Events))
                if (dynamic_cast<ForcedDespawnDelayEvent const*>(event))
                    return true;
            return false;
        }

        bool IsAlive(Map* map, Rare const& rare, time_t now)
        {
            if (rare.pooled && !map->GetPoolData().IsSpawnedObject<Creature>(rare.spawn))
                return false;

            // A loaded spawn may be a spawn_entry one that came out as another entry.
            auto& loaded = map->GetCreatureBySpawnIdStore();
            auto range = loaded.equal_range(rare.spawn);
            if (range.first != range.second)
            {
                for (auto itr = range.first; itr != range.second; ++itr)
                    if (itr->second->GetEntry() == rare.place.entry && itr->second->IsAlive() && !IsLeaving(itr->second))
                        return true;
                return false;
            }

            // An instance is loaded whole, so there it is gone. Elsewhere no one is near it.
            return !map->Instanceable() && map->GetCreatureRespawnTime(rare.spawn) <= now;
        }

        // A boss's encounter on a map, by the creature or spell it is credited by.
        DungeonEncounter const* FindEncounter(DungeonEncounterList const* encounters, uint32 credit)
        {
            if (encounters)
                for (DungeonEncounter const* encounter : *encounters)
                    if (encounter->creditEntry == credit)
                        return encounter;
            return nullptr;
        }

        // The encounters of an instance's difficulty, as Map::UpdateEncounterState() picks them.
        DungeonEncounterList const* EncountersOf(Map* map)
        {
            Difficulty difficulty = map->GetDifficulty();
            if (map->GetId() == MAP_ICECROWN_CITADEL || map->GetId() == MAP_THE_RUBY_SANCTUM) // no lists for heroic
                difficulty = Difficulty(difficulty % 2);
            return sObjectMgr->GetDungeonEncounterList(map->GetId(), difficulty);
        }

        // Whether a boss's encounter is over in an instance, which some bosses outlive.
        bool IsDefeated(Map* map, uint32 credit)
        {
            InstanceMap* instance = map->ToInstanceMap();
            InstanceScript* script = instance ? instance->GetInstanceScript() : nullptr;
            DungeonEncounter const* encounter = script ? FindEncounter(EncountersOf(map), credit) : nullptr;
            return encounter && (script->GetCompletedEncounterMask() & (1 << encounter->dbcEntry->encounterIndex));
        }

        // Whether a boss is still to be fought in an instance.
        bool IsAhead(Map* map, Rare const& boss, time_t now)
        {
            if (!boss.script)
                return IsAlive(map, boss, now) && !IsDefeated(map, boss.place.entry);
            if (boss.script->state >= 0)
            {
                InstanceMap* instance = map->ToInstanceMap();
                InstanceScript* script = instance ? instance->GetInstanceScript() : nullptr;
                if (script && script->GetBossState(uint32(boss.script->state)) == DONE)
                    return false;
            }
            // Some are only fought in heroic.
            DungeonEncounterList const* encounters = EncountersOf(map);
            return (!encounters || FindEncounter(encounters, boss.script->credit)) && !IsDefeated(map, boss.script->credit);
        }

        // Whether a boss a script brings out is for the player's side, and its game event runs. map: the
        // instance the player is in, if it is the boss's; its side counts there.
        bool IsDue(Player* player, Map* map, Maps::ScriptBoss const& boss)
        {
            if (boss.event && !sGameEventMgr->IsActiveEvent(boss.event))
                return false;
            if (boss.team >= TEAM_NEUTRAL)
                return true;
            InstanceMap* instance = map ? map->ToInstanceMap() : nullptr;
            InstanceScript* script = instance ? instance->GetInstanceScript() : nullptr;
            TeamId team = script ? script->GetTeamIdInInstance() : TEAM_NEUTRAL;
            return boss.team == (team == TEAM_NEUTRAL ? player->GetTeamId() : team);
        }

        // The name of a boss's encounter in the player's language, or nothing.
        std::string EncounterName(Player* player, Maps::ScriptBoss const& boss)
        {
            for (uint8 difficulty = 0; difficulty < MAX_DIFFICULTY; ++difficulty)
                if (DungeonEncounter const* encounter = FindEncounter(sObjectMgr->GetDungeonEncounterList(boss.map, Difficulty(difficulty)), boss.credit))
                {
                    char const* name = encounter->dbcEntry->encounterName[player->GetSession()->GetSessionDbcLocale()];
                    if (!name || !*name)
                        name = encounter->dbcEntry->encounterName[sWorld->GetDefaultDbcLocale()];
                    return name ? name : "";
                }
            return "";
        }

        // The N row of a dungeon's rare (flag = a rare elite) or boss (flag = a rare of either kind).
        std::string DescribeCreature(Player* player, CreatureTemplate const* creature, bool flag, std::size_t budget,
            std::string name = "")
        {
            if (name.empty())
            {
                name = creature->Name;
                if (CreatureLocale const* names = sObjectMgr->GetCreatureLocale(creature->Entry))
                    ObjectMgr::GetLocaleString(names->Name, player->GetSession()->GetSessionDbLocaleIndex(), name);
            }
            return Fit(Acore::StringFormat("N,{},{},{},{},{},", creature->Entry, uint32(creature->minlevel),
                uint32(creature->maxlevel), flag ? 1 : 0, uint32(creature->type)), name, budget);
        }

        // The rare creatures that are alive on a map right now, at the spawn point each is up at.
        void HandleRares(Player* player, std::string const& req, std::vector<std::string_view> const& args)
        {
            uint32 id = 0;
            if (args.size() < 3 || !ParseUInt(args[2], id))
            {
                SendError(player, req, "bad");
                return;
            }

            std::vector<std::string> rows;
            uint32 count = 0;
            auto itr = sAreas.find(id);
            if (itr != sAreas.end() && !itr->second.rares.empty())
            {
                MapArea& area = itr->second;
                Viewer viewer;
                viewer.player = player;
                viewer.everything = player->IsGameMaster();
                viewer.progression = ProgressionState(player);
                viewer.phaseMask = PhaseOn(player, area);

                Map* map = LiveMap(viewer, area);
                if (map)
                {
                    time_t const now = GameTime::GetGameTime().count();
                    std::size_t const budget = MAX_PAYLOAD - std::string("RD:" + req).size() - 1;
                    std::unordered_set<std::string> listed;
                    std::unordered_set<uint32> named; // the dungeon's rares already described
                    for (Rare const& rare : area.rares)
                    {
                        if (!InDifficulty(player, rare.place) || !Shows(viewer, rare.place) || !IsAlive(map, rare, now))
                            continue;
                        uint32 entry = rare.place.entry;
                        CreatureTemplate const* creature = map->Instanceable() ? sObjectMgr->GetCreatureTemplate(entry) : nullptr;
                        if (creature && named.insert(entry).second)
                            rows.push_back(DescribeCreature(player, creature, creature->rank == RANK_RARE_ELITE, budget));
                        std::string row = Acore::StringFormat("{},{},{}", entry, rare.place.x, rare.place.y);
                        if (listed.insert(row).second)
                        {
                            rows.push_back(std::move(row));
                            ++count;
                        }
                    }
                }
            }

            Send(player, Acore::StringFormat("RR:{}:{}:{}", req, id, count));
            SendRows(player, "RD:" + req, rows);
            Send(player, "RE:" + req);
        }

        // The bosses on a dungeon's map.
        void HandleBosses(Player* player, std::string const& req, std::vector<std::string_view> const& args)
        {
            uint32 id = 0;
            if (args.size() < 3 || !ParseUInt(args[2], id))
            {
                SendError(player, req, "bad");
                return;
            }

            std::vector<std::string> rows;
            uint32 count = 0;
            auto itr = sAreas.find(id);
            if (itr != sAreas.end() && !itr->second.bosses.empty())
            {
                MapArea& area = itr->second;
                Viewer viewer;
                viewer.player = player;
                viewer.everything = player->IsGameMaster();
                viewer.progression = ProgressionState(player);
                viewer.phaseMask = PhaseOn(player, area);

                if (MapShown(viewer, area))
                {
                    Sift(area);
                    // From outside there is no instance to tell which are still alive.
                    Map* map = player->GetMapId() == area.map ? player->GetMap() : nullptr;
                    time_t const now = GameTime::GetGameTime().count();
                    std::size_t const budget = MAX_PAYLOAD - std::string("BD:" + req).size() - 1;
                    std::unordered_set<uint32> named;
                    for (Rare const& boss : area.bosses)
                    {
                        uint32 entry = boss.place.entry;
                        CreatureTemplate const* creature = sObjectMgr->GetCreatureTemplate(entry);
                        if (!creature || !Shows(viewer, boss.place) || (boss.script && !IsDue(player, map, *boss.script)) || (map && (!InDifficulty(player, boss.place)
                            || !IsAhead(map, boss, now))))
                            continue;
                        // From outside, of a boss with two versions the one of the player's progression.
                        if (!map && boss.version && (boss.version < 0) != (viewer.progression < IP_STATE_WOTLK))
                            continue;
                        // A spawn for each difficulty is one boss still.
                        if (!named.insert(entry).second)
                            continue;
                        rows.push_back(DescribeCreature(player, creature,
                            creature->rank == RANK_RARE || creature->rank == RANK_RARE_ELITE, budget,
                            boss.script && boss.script->named ? EncounterName(player, *boss.script) : ""));
                        rows.push_back(Acore::StringFormat("{},{},{}", entry, boss.place.x, boss.place.y));
                        ++count;
                    }
                }
            }

            Send(player, Acore::StringFormat("BR:{}:{}:{}", req, id, count));
            SendRows(player, "BD:" + req, rows);
            Send(player, "BE:" + req);
        }

        // A world position as a zone map of its zone and a place on it, in 1/10000 of the map.
        bool Locate(uint32 mapId, uint32 zone, float worldX, float worldY, float worldZ, uint32& id, uint16& x, uint16& y)
        {
            auto areas = sZoneAreas.find(zone);
            if (areas == sZoneAreas.end())
                return false;
            for (uint32 candidate : areas->second)
            {
                MapArea const& area = sAreas[candidate];
                if (area.map != mapId || worldZ < area.minHeight || worldZ >= area.maxHeight)
                    continue;
                // World y runs right to left across a map, world x top to bottom.
                float fx = (worldY - area.left) / (area.right - area.left);
                float fy = (worldX - area.top) / (area.bottom - area.top);
                if (!(fx >= 0.0f && fx <= 1.0f && fy >= 0.0f && fy <= 1.0f))
                    continue;
                id = candidate;
                x = uint16(std::lround(fx * 10000.0f));
                y = uint16(std::lround(fy * 10000.0f));
                return true;
            }
            return false;
        }

        // The best of an objective's targets so far: one that is alive beats one waiting to
        // respawn, then the nearest to the player.
        struct Found
        {
            Target const* target = nullptr;
            Creature const* creature = nullptr; // when it is loaded and alive
            uint32 state = TARGET_RESPAWN;
            float x = 0.0f;
            float y = 0.0f;
            float z = 0.0f;
            float distance = 0.0f; // squared
        };

        void Consider(Player* player, Map* map, Viewer const& viewer, uint32 entry, time_t now, Found& best)
        {
            auto spawns = sTargets.find(entry);
            if (spawns == sTargets.end())
                return;

            auto& loaded = map->GetCreatureBySpawnIdStore();
            for (Target& target : spawns->second)
            {
                if (target.place.map != map->GetId())
                    continue;
                // Worked out once, the first time it is asked for: a spawn whose zone isn't saved.
                if (!target.located)
                {
                    target.place.zone = FindPlace(target.place.phaseMask, target.place.map, target.x, target.y, target.z).zone;
                    target.located = true;
                }
                if (!Shows(viewer, target.place))
                    continue;

                Found found;
                found.target = &target;
                found.x = target.x;
                found.y = target.y;
                found.z = target.z;
                auto range = loaded.equal_range(target.spawn);
                if (range.first != range.second)
                {
                    // A spawn_entry spawn may have come out as another creature.
                    bool here = false;
                    for (auto itr = range.first; itr != range.second; ++itr)
                    {
                        if (itr->second->GetEntry() != entry)
                            continue;
                        here = true;
                        if (itr->second->IsAlive())
                        {
                            found.creature = itr->second;
                            break;
                        }
                    }
                    if (!here)
                        continue;
                    if (found.creature)
                    {
                        found.state = TARGET_LIVE;
                        found.x = found.creature->GetPositionX();
                        found.y = found.creature->GetPositionY();
                        found.z = found.creature->GetPositionZ();
                    }
                }
                else
                {
                    if (target.pooled && !map->GetPoolData().IsSpawnedObject<Creature>(target.spawn))
                        continue;
                    found.state = map->GetCreatureRespawnTime(target.spawn) <= now ? TARGET_SPAWN : TARGET_RESPAWN;
                }

                float dx = found.x - player->GetPositionX();
                float dy = found.y - player->GetPositionY();
                found.distance = dx * dx + dy * dy;
                bool alive = found.state != TARGET_RESPAWN;
                bool bestAlive = best.target && best.state != TARGET_RESPAWN;
                if (!best.target || (alive && !bestAlive) || (alive == bestAlive && found.distance < best.distance))
                    best = found;
            }
        }

        // Where the targets of the asked quests' open objectives are now, for those that move about.
        void HandleObjectives(Player* player, std::string const& req, std::vector<std::string_view> const& args)
        {
            std::vector<std::string> rows;
            Map* map = player->GetMap();
            if (args.size() >= 3 && map && !map->Instanceable())
            {
                Viewer viewer;
                viewer.player = player;
                viewer.everything = player->IsGameMaster();
                viewer.progression = ProgressionState(player);
                viewer.phaseMask = player->GetPhaseMask();

                int locale = player->GetSession()->GetSessionDbLocaleIndex();
                std::size_t const budget = MAX_PAYLOAD - std::string("OD:" + req).size() - 1;
                time_t const now = GameTime::GetGameTime().count();
                QuestStatusMap& statuses = player->getQuestStatusMap();

                auto add = [&](uint32 questId, uint32 objective, std::vector<uint32> const& sources)
                {
                    // Every creature that counts for it must move about in a few places: an item a
                    // rare drops that a common mob all over the zone drops too is the quest area's.
                    if (!std::all_of(sources.begin(), sources.end(), [](uint32 entry) { return sMovingEntries.count(entry) != 0; }))
                        return;
                    Found best;
                    for (uint32 entry : sources)
                        Consider(player, map, viewer, entry, now, best);
                    if (!best.target)
                        return;

                    uint32 zone = best.creature ? best.creature->GetZoneId() : best.target->place.zone;
                    uint32 area = 0;
                    uint16 x = 0, y = 0;
                    if (!Locate(map->GetId(), zone, best.x, best.y, best.z, area, x, y))
                        return;

                    uint32 entry = best.target->place.entry;
                    CreatureTemplate const* creature = sObjectMgr->GetCreatureTemplate(entry);
                    if (!creature)
                        return;
                    std::string name = creature->Name;
                    if (CreatureLocale const* names = sObjectMgr->GetCreatureLocale(entry))
                        ObjectMgr::GetLocaleString(names->Name, locale, name);
                    rows.push_back(Fit(Acore::StringFormat("{},{},{},{},{},{},{},", questId, objective, entry, area, x, y,
                        best.state), name, budget));
                };

                std::unordered_set<uint32> asked;
                for (std::string_view text : Split(args[2], ','))
                {
                    uint32 questId = 0;
                    if (asked.size() >= MAX_OBJECTIVE_QUESTS)
                        break;
                    if (!ParseUInt(text, questId) || !asked.insert(questId).second)
                        continue;
                    Quest const* quest = sObjectMgr->GetQuestTemplate(questId);
                    auto status = statuses.find(questId);
                    if (!quest || status == statuses.end() || status->second.Status != QUEST_STATUS_INCOMPLETE)
                        continue;

                    for (uint8 i = 0; i < QUEST_OBJECTIVES_COUNT; ++i)
                    {
                        int32 npc = quest->RequiredNpcOrGo[i];
                        if (npc <= 0 || status->second.CreatureOrGOCount[i] >= quest->RequiredNpcOrGoCount[i])
                            continue;
                        auto sources = sCreditSources.find(uint32(npc));
                        if (sources != sCreditSources.end())
                            add(questId, i, sources->second);
                    }
                    for (uint8 i = 0; i < QUEST_ITEM_OBJECTIVES_COUNT; ++i)
                    {
                        uint32 item = quest->RequiredItemId[i];
                        if (!item || status->second.ItemCount[i] >= quest->RequiredItemCount[i])
                            continue;
                        auto droppers = sItemDroppers.find(item);
                        if (droppers != sItemDroppers.end())
                            add(questId, QUEST_OBJECTIVES_COUNT + i, droppers->second);
                    }
                }
            }

            Send(player, Acore::StringFormat("OR:{}:{}", req, rows.size()));
            SendRows(player, "OD:" + req, rows);
            Send(player, "OE:" + req);
        }

        // Tells those near a treasure chest that just went, looted or otherwise, so that their
        // addon asks again. Only players who have asked for chests, which leaves out bots. Called
        // for every object's change of loot state, from the maps' own threads: sChestSessions is
        // only written between map updates.
        void ChestGone(GameObject* chest)
        {
            if (!sConfig.enabled || sChestSessions.empty() || !chest->GetSpawnId() || !sTreasures.count(chest->GetEntry()))
                return;

            for (auto const& session : sChestSessions)
            {
                Player* player = ObjectAccessor::FindPlayerByLowGUID(session.first);
                if (player && player->IsWithinDistInMap(chest, chest->GetVisibilityRange()))
                    Send(player, "TG:0");
            }
        }

        // ---- dispatch --------------------------------------------------------------------------

        void LoadConfig()
        {
            sConfig.enabled = sConfigMgr->GetOption<bool>("QuestMap.Enable", true);
            sConfig.saveZoneData = sConfigMgr->GetOption<bool>("QuestMap.SaveZoneData", true);
            sConfig.maxPinsPerGiver = std::clamp<uint32>(sConfigMgr->GetOption<uint32>("QuestMap.MaxPinsPerGiver", 3), 1, 20);
            sConfig.movingTargetMaxPlaces = std::clamp<uint32>(sConfigMgr->GetOption<uint32>("QuestMap.MovingTargetMaxPlaces", 3), 1, 100);
            sConfig.hideLockedContinents = sConfigMgr->GetOption<bool>("QuestMap.HideLockedContinents", true);
            sConfig.progressionEnabled = sConfigMgr->GetOption<bool>("IndividualProgression.Enable", false, false);
            sConfig.progressionLimit = sConfigMgr->GetOption<uint8>("IndividualProgression.ProgressionLimit", 0, false);
            sConfig.zulGurubState = sConfigMgr->GetOption<uint8>("IndividualProgression.RequiredZulGurubProgression", 3, false);
            sConfig.zulAmanState = sConfigMgr->GetOption<uint8>("IndividualProgression.RequiredZulAmanProgression", 12, false);
        }

        bool TakeToken(SessionState& state)
        {
            uint32 now = getMSTime();
            if (state.lastRefill)
                state.tokens = std::min(REQUEST_BURST, state.tokens + getMSTimeDiff(state.lastRefill, now) * REQUEST_RATE / 1000.0f);
            state.lastRefill = now;
            if (state.tokens < 1.0f)
                return false;
            state.tokens -= 1.0f;
            return true;
        }

        void Dispatch(Player* player, std::string_view message)
        {
            std::vector<std::string_view> args = Split(message, ':');
            if (args.size() < 2 || args.size() > 8)
                return;

            std::string_view command = args[0];
            std::string req(args[1].substr(0, 12));

            if (command == "HELLO")
                HandleHello(player, req);
            else if (command == "A")
            {
                if (TakeToken(sSessions[player->GetGUID().GetCounter()]))
                    HandleArea(player, req, args);
                else
                    SendError(player, req, "busy");
            }
            else if (command == "I")
            {
                if (TakeToken(sItemSessions[player->GetGUID().GetCounter()]))
                    HandleItems(player, req, args);
                else
                    SendError(player, req, "busy");
            }
            else if (command == "T")
            {
                if (TakeToken(sChestSessions[player->GetGUID().GetCounter()]))
                    HandleTreasures(player, req, args);
                else
                    SendError(player, req, "busy");
            }
            else if (command == "R")
            {
                if (TakeToken(sRareSessions[player->GetGUID().GetCounter()]))
                    HandleRares(player, req, args);
                else
                    SendError(player, req, "busy");
            }
            else if (command == "B")
            {
                if (TakeToken(sBossSessions[player->GetGUID().GetCounter()]))
                    HandleBosses(player, req, args);
                else
                    SendError(player, req, "busy");
            }
            else if (command == "O")
            {
                if (TakeToken(sObjectiveSessions[player->GetGUID().GetCounter()]))
                    HandleObjectives(player, req, args);
                else
                    SendError(player, req, "busy");
            }
            else
                SendError(player, req, "unknown");
        }
    }
}

using namespace QuestMap;

class QuestMapPlayerScript : public PlayerScript
{
public:
    QuestMapPlayerScript() : PlayerScript("QuestMapPlayerScript",
        { PLAYERHOOK_CAN_PLAYER_USE_PRIVATE_CHAT, PLAYERHOOK_ON_LOGOUT }) { }

    // The addon whispers itself; swallow those messages so they never show up as chat.
    bool OnPlayerCanUseChat(Player* player, uint32 /*type*/, uint32 lang, std::string& msg, Player* receiver) override
    {
        if (lang != LANG_ADDON || !receiver || receiver != player)
            return true;

        std::string const prefixTab = std::string(PREFIX) + "\t";
        if (msg.compare(0, prefixTab.size(), prefixTab) != 0)
            return true;

        if (!sConfig.enabled)
        {
            Send(player, "OFF:0");
            return false;
        }

        Dispatch(player, std::string_view(msg).substr(prefixTab.size()));
        return false;
    }

    void OnPlayerLogout(Player* player) override
    {
        sSessions.erase(player->GetGUID().GetCounter());
        sItemSessions.erase(player->GetGUID().GetCounter());
        sChestSessions.erase(player->GetGUID().GetCounter());
        sRareSessions.erase(player->GetGUID().GetCounter());
        sBossSessions.erase(player->GetGUID().GetCounter());
        sObjectiveSessions.erase(player->GetGUID().GetCounter());
    }
};

class QuestMapGameObjectScript : public AllGameObjectScript
{
public:
    QuestMapGameObjectScript() : AllGameObjectScript("QuestMapGameObjectScript") { }

    // A chest goes to this state once everything in it is taken.
    void OnGameObjectLootStateChanged(GameObject* go, uint32 state, Unit* /*unit*/) override
    {
        if (state == GO_JUST_DEACTIVATED)
            ChestGone(go);
    }
};

class QuestMapWorldScript : public WorldScript
{
public:
    QuestMapWorldScript() : WorldScript("QuestMapWorldScript",
        { WORLDHOOK_ON_AFTER_CONFIG_LOAD, WORLDHOOK_ON_STARTUP }) { }

    void OnAfterConfigLoad(bool /*reload*/) override
    {
        LoadConfig();
    }

    // After every spawn and quest is loaded and before the maps update: the index reads zones
    // from the map files. Built even while disabled, so turning it on with a config reload works.
    void OnStartup() override
    {
        Build();
    }
};

void AddQuestMapScripts()
{
    new QuestMapPlayerScript();
    new QuestMapGameObjectScript();
    new QuestMapWorldScript();
}
