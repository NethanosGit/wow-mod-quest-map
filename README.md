# Quest Map

An [AzerothCore](https://www.azerothcore.org/) (WotLK 3.3.5a) module that puts quest givers on the
world map, the way retail does.

The 3.3.5 client only knows the creatures the server has sent it, the ones within visibility range
(100 yards on a continent), so a quest giver's "!" turns up on the minimap only once you're nearly
there. With this module, a map addon asks the server which quest givers are on the zone map it
shows, and the server answers with the ones whose quests you can take right now.

- **The core's own rules.** A giver is listed for a quest when the core would show its "!": the
  quest isn't in your log or done, and you meet its level, class, race, skill, reputation,
  prerequisite quests, conditions and daily/weekly limits (`Player::CanSeeStartQuest` and
  `SatisfyQuestLevel`, as in `Player::GetQuestDialogStatus`).
- **Creatures and objects.** Quest-starting objects (wanted posters, books) count too.
- **What you can see.** Spawns from game events only while the event runs (holiday quests and
  their givers included); phasing on the map you stand in; hostile factions left out. A
  `spawn_entry` spawn gets a pin for each of its creatures that gives quests.
- **mod-individual-progression.** Givers that IP's visibility scripts (`npc_ipp_*`, `gobject_ipp_*`)
  hide at your progression are left out, and so is Outland before TBC and Northrend before WotLK.
  Quests that IP gates by condition are covered by the conditions check.
- **Quests started by items.** The module also tells the addon which item-started quests you can
  take, so that it can show where their items drop.
- **Treasure chests.** The module tells the addon which treasure chests are up right now on a zone
  map, near a player or not: picked by their spawn pool and not looted and waiting to respawn.
- **Starting zones, caves and dungeons.** The maps of Trimitor's
  [WDM patch](https://github.com/Trimitor/WDM-patch), which Project Reforged includes, are answered
  for as well: a starting zone's map lists what is in that zone alone, a cave's what is really inside
  it, and a dungeon's floor what is on that floor. The client's own Wrath dungeon maps need no patch.
  A dungeon's rares and chests are those of the instance you are in.
- **Quest markers in dungeons and raids.** The game's own data has next to none for Classic and Burning
  Crusade dungeons. [SQL](#dungeon-quest-markers) adds them for 647 quests: the usual numbers, and the "?"
  of a hand-in, on the dungeon's map. They are the client's own markers, so they need no addon.
- **Repeatable and trivial quests** are flagged, so the addon can draw a blue "!" or hide the grey
  low-level ones (`Quests.LowLevelHideDiff`).

> This is a fork of [buildthehomelab/wow-mod-quest-map](https://github.com/buildthehomelab/wow-mod-quest-map).
> It adds a Windows build fix, quest kind flags, Dalaran quest givers and the
> [QuestMap addon](#questmap-addon). See [Changes in this fork](#changes-in-this-fork).

The map addon to use with it is
[EvilTactician's DragonUI fork](https://github.com/EvilTactician/wow-addon-DragonUI): its world map
draws the pins, lists the quests in the pin's tooltip, holds the filter menu for everything below, and
opens a dungeon's map when you click its entrance (3.2.40 and later). It builds on
[buildthehomelab's edition](https://github.com/buildthehomelab/wow-addon-DragonUI), which this module
was written for and which lacks some of that, such as handing the quest tracker's TomTom waypoints to
QuestMap. Without this module DragonUI simply shows no quest givers.

## Install

Needs an AzerothCore from 18 December 2026 or newer (from 1 January 2027 for the playerbots version):
older ones don't compile with this module.

```bash
cd azerothcore/modules
git clone https://github.com/NethanosGit/wow-mod-quest-map.git mod-quest-map
```

Clone it into `mod-quest-map` exactly: AzerothCore derives the loader symbol
(`Addmod_quest_mapScripts`) from the folder name. Re-run CMake, build, and copy
`conf/mod_quest_map.conf.dist` to `mod_quest_map.conf` next to `worldserver.conf`.

The server applies the module's SQL by itself when it starts. On the first start the module works out the zone of every quest giver
spawn without one from the map files and, with `QuestMap.SaveZoneData = 1`, saves it in
`creature.zoneId` / `gameobject.zoneId`, so that start takes a little longer.

### Dungeon quest markers

`data/sql/db-world/mod_quest_map_dungeon_quest_markers.sql` adds rows to `quest_poi` and
`quest_poi_points`, with ids from 200 to 299, which the game's own don't use. It changes none of the
game's rows, but it clears that range first: move any markers of your own out of it.

- The places are where the targets and quest NPCs spawn, with
  [mod-individual-progression](https://github.com/Grimfeather/mod-individual-progression) and without.
- Quests that a script or a place completes are marked where that happens, and escorts where they end.
- One set is outdoors: the wind stones of Silithus, for the six quests of the Abyssal Council.
- Left out: items that most of a dungeon's creatures drop, such as Zul'Gurub's coins, and targets that
  only a script or an event brings.
- **Without Project Reforged's or Trimitor's maps**, the Classic and Burning Crusade markers have no map
  to show on. They do no harm, but if you don't want them, delete the SQL file before starting the
  server. If it has already run, use the one in `data/sql/uninstall`.
- Removing the module leaves the markers in the database: run the file in `data/sql/uninstall` for that too.

## QuestMap addon

`Addons/QuestMap` is a **client addon**, not part of the server module. It goes in your game
client:

1. Download or clone this repository.
2. Copy the `Addons/QuestMap` folder into `WoW\Interface\AddOns`, so that you end up with
   `WoW\Interface\AddOns\QuestMap\QuestMap.toc`.
3. Restart the game and enable **QuestMap** in the AddOns list on the character screen.

The server needs this module for the addon to know which quest givers have a quest for you.

What it does:

- Quest giver icons on the minimap, with an icon for each kind of quest.
- The paths of moving quest givers on the world map and the minimap.
- Quests started by a looted item (from a creature, a chest or other object, or a container found
  on either) on the world map: one icon per quest and zone, and when the item drops at several
  spawn points, a gold outline around them while the icon is hovered (or always, in the settings). A rare that drops one has the icon beside its skull and
  names the quest in its tooltip. Items dropped by more than 10 kinds of creature are left out, as
  are places no zone map shows (instances, game events, scripted spawns). Toggle: **Show Quest Item
  Drops** in DragonUI's map filter menu, or in the QuestMap > Quests settings. Needs the module's `I`
  request.
- Rares and rare elites on the world map, off until you tick **Show Rares** in DragonUI's map
  filter menu or in the QuestMap > Rares settings (each character has its own setting). A skull
  marks the spawn point each rare that is alive is up at, as the server says (a killed one has no
  skull until it respawns), and hovering it draws the patrol path in red. The tooltip gives its name, level and
  creature type. The skulls are on the minimap too (a setting of its own). Needs the module's `R` request.
  Most dungeon rares are only there in some runs: one that isn't in yours has no skull.
- Dungeon bosses on the world map: a gold skull at each one, with its name and level when hovered.
  Inside the dungeon a dead boss has no skull; from outside all are shown. **Show Dungeon Bosses** in
  DragonUI's map filter menu, listed while a dungeon's map is open, or a setting under QuestMap > Rares
  turns them off. A boss only a script brings out (Ragnaros, Attumen, Grubbis) has its skull where it
  appears, until its encounter is done; the Icecrown Gunship Battle's is where your side boards, and
  the Chess Event's in Karazhan is in the middle of the board. Bosses the game lists no encounter for
  (the Mechanar's gatewatchers, the Violet Hold's prisoners, the Frostsworn General, Sister Svalna)
  and those that only come out later (Atal'alarion, Dreamscythe and Weaver in the Sunken Temple) have
  one too. With mod-individual-progression, Naxxramas and Onyxia's Lair show their level 60 bosses from
  outside before WotLK, and the level 80 ones from then on. The Black Morass's three come out of portals
  here and there and aren't shown. A boss that is a rare as well has the gold skull alone, and its rare's
  skull with this off. Needs the module's `B` request.
- Treasure chests that are up now on the world map. Chests close together share one icon in the
  middle of them, with a gold outline around them while it is hovered (or always, in the settings).
  The tooltip names them and what opens the locked ones. Characters other than rogues aren't shown
  the chests only Lockpicking opens (ones a key opens too are shown). The list is asked for again every 30
  seconds while the map is open, and after a chest near you is looted away. Toggle: **Show Treasure Chests** in DragonUI's map filter menu, or
  in the QuestMap > Treasures settings (each character has its own setting, off until ticked). Each
  chest is on the minimap too (a setting of its own), asked for again every 60 seconds. Counted
  as treasure: chests, footlockers, strongboxes, lockboxes, coffers, trunks and caches whose loot
  isn't only quest items. Needs the module's `T` request.
- Quest targets that move: creatures your tracked quests need (to kill, or for an item they drop)
  that patrol, wander far or have several spawn points, and are in no more than 3 places at once
  (named patrollers and rares, not a group of mobs along a road, whose quest area already covers
  them). A yellow star marks where the nearest one of each open objective is now, on the world map and the minimap, asked for again every 12
  seconds and soon after your progress changes. Its tooltip names the creature and the quest, and
  says whether it is there now, at its spawn point (no player is near it, so it waits there), or
  dead and respawning (a faded star). Where the rare map shows a creature's skull (and its patrol
  path), it gets no star there; the waypoint still follows it. Instances are left out. Needs the
  module's `O` request.
- All of the above on the map patch's starting zone maps. Its caves and the dungeons show quest
  givers, rares and treasure chests, on the world map and the minimap; in a dungeon the last two only
  while you are inside. Patrol paths, quest item drops and moving targets aren't covered in dungeons.
- With TomTom and the objective tracker of
  [EvilTactician's DragonUI fork](https://github.com/EvilTactician/wow-addon-DragonUI): setting a quest's TomTom waypoint from the tracker
  hands it to QuestMap, which moves it onto the quest's moving target and keeps it there (checked
  every 4 seconds; moved once the target has gone 15 yards), until you arrive, remove it or finish
  the objective. On another continent the waypoint waits where it is. Quests without a moving target keep the tracker's waypoint. Other add-ons can do
  the same with `QuestMapAPI.FollowQuest(questID, uid)`. Both are in the QuestMap > Quests
  settings. `/qm targets` lists the targets the server last sent.
- With DragonUI (optional dependency): restyles the world map's quest giver and turn-in pins, draws
  the quest givers of Dalaran and dungeon floors, and adds service icons (trainers, vendors, mailboxes and more) with
  toggles in the map filter menu. The quest giver pins need a DragonUI version that shows this
  module's quest givers; [EvilTactician's fork](https://github.com/EvilTactician/wow-addon-DragonUI) is
  the one this addon is developed with.
- Settings: `/qm` or Interface > AddOns > QuestMap. Icon sizes and line width are on the first page;
  everything about quests is under **Quests**.

### Rebuilding the addon's data

`Data.lua`, `Quests.lua`, `Places.lua`, `Rares.lua` and `Drops.lua` were generated from one server's world database. If yours
differs, rebuild them with Python 3 from `Addons/QuestMap/tools`, then copy the addon to the client
again:

```bash
python generate_data.py      # paths of moving quest givers
python generate_quests.py    # quest kinds
python generate_places.py    # trainers, vendors and other services
python generate_rares.py     # rare spawn points and their paths
python generate_drops.py     # where items that start quests drop
```

`Maps.lua` and the module's `src/QuestMapMaps.h` hold the map patch's maps and don't depend on the
database. A new version of the patch with other maps needs both rebuilt, and the server with them:

```bash
python generate_maps.py --patch <a clone of WDM-patch> --maps <the server's maps folder>
```

The other scripts only read the database. Their defaults are a local Windows install: use `--help` to see
the options for the `mysql` client path, the database login and the DBC folder.

`make_class_icons.py` (needs Pillow) cuts the class icons from a JiberishIcons class sheet.

### Credits

The addon includes work from other projects, which belongs to its authors under their own terms
and is not covered by this repository's MIT license:

- Path geometry and drawing (`Draw.lua`) adapted from Questie-335, after Questie PR #8026 by
  Logonz. Questie is licensed under the GPL.
- Quest icons from DialogueUI and Questie (the monthly icon is a recoloured one).
- Class icons cut from JiberishIcons.
- Vendor item lists from Questie.
- Rare skull icons from AzeriteUI.
- Treasure chest icon from Questie-335.
- Starting zone, cave and dungeon map data (`Maps.lua`, `src/QuestMapMaps.h`) from Trimitor's
  [WDM patch](https://github.com/Trimitor/WDM-patch).
- Service icons based on World of Warcraft artwork, (c) Blizzard Entertainment.

## Changes in this fork

Based on upstream commit `3e37483`.

| Change | Where |
|---|---|
| Windows build fix: a variable named `near` clashed with a macro in the Windows headers, so it is now `duplicate`. | `src/QuestMap.cpp` |
| Quest kind flags added to the `Q` row: 4 daily, 8 weekly, 16 monthly, 32 event, 64 PvP, 128 object. | `src/QuestMap.cpp` |
| Quest givers in Dalaran, which showed on no map before: each floor is its own area, `504001` (city) and `504002` (Underbelly). | `src/QuestMap.cpp` |
| The QuestMap client addon. | `Addons/QuestMap` |
| Rare spawns, patrol paths and kill marks on the addon's world map. | `Addons/QuestMap` |
| Quests started by looted items on the addon's world map, with the `I` request that lists the ones you can take. | `src/QuestMap.cpp`, `Addons/QuestMap` |
| Treasure chests that are up now on the addon's world map, with the `T` request that lists them. | `src/QuestMap.cpp`, `Addons/QuestMap` |
| Quest targets that move, on the addon's maps and followed by a TomTom waypoint, with the `O` request that says where they are now. | `src/QuestMap.cpp`, `Addons/QuestMap` |
| Quest markers in 53 dungeons and raids, where the game's own data has none. | `data/sql` |
| Markers on the starting zone, cave and dungeon maps of Trimitor's WDM patch (Project Reforged). | `src/QuestMapMaps.h`, `src/QuestMap.cpp`, `Addons/QuestMap` |

Flags 1 and 2 and the `A` request are unchanged. The protocol version is now 2, as `I` and `R` changed
shape: a client that checks for version 1 exactly has to accept 2 as well.

## Config

| Option | Default | |
|---|---|---|
| `QuestMap.Enable` | 1 | Master switch. |
| `QuestMap.SaveZoneData` | 1 | Save worked-out spawn zones for later starts. |
| `QuestMap.MaxPinsPerGiver` | 3 | Pins one giver gets on one zone map at most. |
| `QuestMap.HideLockedContinents` | 1 | With IP: no givers on continents not open yet. Naxxramas isn't held back: its level 60 version opens in Classic. |
| `QuestMap.MovingTargetMaxPlaces` | 3 | `O` covers creatures in at most this many places at once (a spawn pool counts once). Read at startup. |

## Protocol

Addon messages with the prefix `QMP`, whispered by the client to itself and answered the same way.
Fields are `:`-separated, rows `;`, values `,`; names escape `,;:|%` as `%XX`.

```
HELLO:<req>:<protocol>   -> HI:<req>:<version>:<flags>
A:<req>:<map area>       -> AR:<req>:<map area>:<givers>, AD:<req>:<rows>..., AE:<req>
    G,<n>,<x>,<y>,<name>                    a quest giver; x, y in 1/10000 of the map
    Q,<n>,<quest>,<level>,<flags>,<title>   one of giver n's quests; flags 1 repeatable, 2 trivial
                                            4 daily, 8 weekly, 16 monthly, 32 event, 64 PvP, 128 object
I:<req>:<map area>:<quest>,<quest>,...
                         -> IR:<req>:<map area>:<quests>, ID:<req>:<rows>..., IE:<req>
    I,<quest>,<level>,<flags>,<title>       one of the asked quests, started by an item, which you
                                            can take and hold no item of; none on a map you can't
                                            see yet. The addon asks about its quests for that map
T:<req>:<map area>       -> TR:<req>:<map area>:<chests>, TD:<req>:<rows>..., TE:<req>
    N,<entry>,<skill>,<key>,<name>          a kind of treasure chest: Lockpicking it needs (0 none)
                                            and its key item's name ("-" none)
    C,<entry>,<x>,<y>                       a chest of that kind that is up now
TG:0                                        unasked: a treasure chest near you is gone (sent to
                                            players who have sent a T request)
R:<req>:<map area>       -> RR:<req>:<map area>:<count>, RD:<req>:<rows>..., RE:<req>
    <entry>,<x>,<y>                         a rare that is alive now, at the spawn point it is up at
    N,<entry>,<level>,<max level>,<elite>,<type>,<name>
                                            in a dungeon, before the first of each: what it is
B:<req>:<map area>       -> BR:<req>:<map area>:<count>, BD:<req>:<rows>..., BE:<req>
    N,... and <entry>,<x>,<y>               a dungeon's bosses, in rows as for R: those still ahead in
                                            the instance you are in, or from outside of it all of them.
                                            <elite> 1 is a boss that is a rare as well
O:<req>:<quest>,<quest>,...
                         -> OR:<req>:<count>, OD:<req>:<rows>..., OE:<req>
    <quest>,<objective>,<entry>,<map area>,<x>,<y>,<state>,<name>
                                            for each open objective of the asked quests (in your
                                            log, up to 25) whose creature moves about, the nearest
                                            one on your map. <objective> 0-3 a creature objective,
                                            4-9 an item one (dropped by it). <state> 0 alive where
                                            it stands now, 1 alive at its spawn point (no player
                                            near), 2 dead, respawning at its spawn point
```

The protocol version is 2: `I` carries the quests asked about, and `R` rows the place. `O` is an
addition (HI flag 16); a module without it answers `ERR:<req>:unknown`.

A creature moves about when one of its spawns walks a waypoint path (`creature.MovementType` 2, a
`creature_addon` or `creature_template_addon` path, or a SmartAI waypoint action), follows a
formation leader that does, wanders 15 yards or more, or is picked by a spawn pool; and it is in
no more than `QuestMap.MovingTargetMaxPlaces` places at once (spawns, with a pool counted once). An
objective is covered only when every creature that counts for it is. Credit from
another creature (`KillCredit1/2`) and items in `creature_loot_template` (not from references)
count. A spawn's zone that isn't saved is worked out the first time it is asked for.

Dalaran and most dungeons have a map for each floor: ask for `504001` (the city) or `504002` (the
Underbelly), the area id * 1000 + the floor. The floor is `GetCurrentMapDungeonLevel()`, less 1 where
`DungeonUsesTerrainMap()`; a map without floors, or that terrain map, is asked for by its area id
alone. DragonUI doesn't ask for floors.

`<map area>` is the WorldMapArea.dbc id, `GetCurrentMapAreaID() - 1` on the client. Continent
and world maps answer with no givers. Each character may ask about 1 map a second (bursts of 8, for each kind of request);
past that the answer is `ERR:<req>:busy`.

## License

MIT, except for the third-party work listed under [Credits](#credits).
