#!/usr/bin/env python3
"""Builds the maps the client's own files lack: QuestMap/Maps.lua for the addon and
src/QuestMapMaps.h for the server module.

They are the starting zones, caves and dungeons of Trimitor's WDM patch, which Project Reforged
includes (https://github.com/Trimitor/WDM-patch), and the dungeons of the 3.3.5 client. Run again
when a new version of that patch changes its maps:

    python generate_maps.py --patch <a clone of WDM-patch> --maps <the server's maps folder>
"""

import argparse
import struct
from collections import defaultdict
from pathlib import Path

CONTINENTS = (0, 1, 530, 571)
BATTLEGROUNDS = (30, 489, 529, 559, 562, 566, 572, 607, 617, 618, 628)
EBON_HOLD = 609                  # the death knights' start: a zone map of its own to the core
CUSTOM_AREA = 6000               # the patch's own AreaTable ids start here
FIRST_CAVE = 1000                # ... and its caves' WorldMapArea ids
TERRAIN = -1                     # WorldMapArea.DefaultDungeonFloor: the first map is the terrain
# The zones of the caves whose map names no parent: the Scarlet Monastery's and the Deadmines' entrances.
CAVE_ZONES = {1013: 85, 1017: 40}
# Building parts the client's table leaves out, as map -> (part, DungeonMap id): the platform over the
# Oculus, whose place the client shows on the Band of Alignment.
EXTRA_PARTS = {578: (24752, 46)}
# Bosses whose spawn point isn't where they are met, as entry -> map, x, y, z: Nightbane flies about
# outside of Karazhan and lands on the Master's Terrace.
BOSS_PLACES = {17225: (532, -11142.712, -1891.193, 92.250)}
# Bosses DungeonEncounter.dbc has no encounter for, by map and entry: the core doesn't flag them as
# bosses. Their places are those of their spawns.
UNLISTED_BOSSES = [
    (554, 19218),  # Gatewatcher Gyro-Kill
    (554, 19710),  # Gatewatcher Iron-Hand
    (608, 29266),  # Xevozz
    (608, 29312),  # Lavanthor
    (608, 29313),  # Ichoron
    (608, 29314),  # Zuramat the Obliterator
    (631, 37126),  # Sister Svalna
    (668, 36723),  # Frostsworn General
]
# Bosses a script brings out, or whose encounter is credited by a spell: the world database has no
# spawn the module can go by. Places from the core's scripts and tables, as map, creature shown, credit
# of its encounter in instance_encounters (a creature or a spell), whether it goes by the encounter's
# name, x, y, z, and for a few: the side it is for (0 Alliance, 1 Horde, 2 both), the game event it comes
# with and the boss state of the instance's script that tells it is over, where the credit does not (-1).
# The Black Morass's three come out of any of four portals and are left out.
SCRIPT_BOSSES = [
    (36, 643, 643, False, -289.453, -513.009, 49.679),  # Sneed, in his shredder
    (43, 3654, 3654, False, 151.27, 252.26, -102.82),  # Mutanus the Devourer
    (90, 7361, 7361, False, -495.24, -90.808, -149.493),  # Grubbis
    (109, 8443, 8443, False, -466.86, 272.31, -90.74),  # Avatar of Hakkar
    (129, 7355, 7355, False, 2487.94, 804.222, 43.107),  # Tuten'kash
    (209, 7273, 7273, False, 1659.43, 1180.5, 1.05),  # Gahz'rilla
    (209, 7275, 7275, False, 1886.3, 1199.65, 8.87),  # Shadowpriest Sezz'ziz
    (209, 7796, 7796, False, 1881.06, 1199.7, 8.87),  # Nekrum Gutchewer
    (229, 10264, 10264, False, 80.0, -280.0, 93.0),  # Solakar Flamewreath
    (229, 10268, 10268, False, -167.956, -411.784, 76.231),  # Gizrul the Slavener
    (229, 10584, 10584, False, -28.57, -395.78, 48.78),  # Urok Doomhowl
    (230, 10096, 10096, True, 644.3, -175.989, -53.739),  # Ring of Law
    (289, 10506, 10506, False, 314.867, 90.302, 101.646),  # Kirtonos the Herald
    (309, 14515, 14515, False, -11561.9, -1627.868, 41.299),  # High Priestess Arlokk
    # The Edge of Madness's four, two weeks each. Only one of them has the credit.
    (309, 15082, 15083, False, -11901.229, -1906.366, 65.358, 2, 27, 9),  # Gri'lek
    (309, 15083, 15083, False, -11901.229, -1906.366, 65.358, 2, 28, 9),  # Hazza'rah
    (309, 15084, 15083, False, -11901.229, -1906.366, 65.358, 2, 29, 9),  # Renataki
    (309, 15085, 15083, False, -11901.229, -1906.366, 65.358, 2, 30, 9),  # Wushoolay
    (309, 15114, 15114, False, -11688.5, -1723.74, -5.78),  # Gahz'ranka
    (329, 10439, 10439, False, 4032.2, -3378.06, 119.75),  # Ramstein the Gorger
    (329, 10813, 10813, False, 3415.84, -3044.54, 136.814),  # Balnazzar, as Dathrohan
    (409, 11502, 11502, False, 838.308, -831.467, -232.185),  # Ragnaros
    (409, 12018, 12018, False, 759.542, -1173.43, -118.974),  # Majordomo Executus
    (469, 11583, 11583, False, -7587.76, -1261.43, 482.21),  # Nefarian, at Lord Victor Nefarius
    (531, 15517, 15517, False, -9173.09, 2107.33, -65.086),  # Ouro
    (532, 16152, 16152, False, -11126.3, -1929.11, 49.329),  # Attumen the Huntsman, at Midnight
    (532, 16816, 22520, True, -11080.659, -1876.299, 221.153, 2, 0, 8),  # Chess Event: Echo of Medivh, mid-board
    (533, 16063, 59450, True, 2528.79, -2948.58, 245.633),  # The Four Horsemen
    (534, 17767, 17767, False, 4936.22, -1513.44, 1327.19),  # Rage Winterchill
    (534, 17808, 17808, False, 4938.75, -1510.62, 1327.08),  # Anetheron
    (534, 17842, 17842, False, 5526.62, -2449.26, 1468.58),  # Azgalor
    (534, 17888, 17888, False, 5526.32, -2449.31, 1468.57),  # Kaz'rogal
    (543, 17537, 17537, False, -1406.5, 1746.5, 81.2),  # Vazruden
    (548, 21217, 21217, False, 38.457, -417.324, -18.917),  # The Lurker Below
    (552, 20912, 20912, False, 445.763, -191.639, 44.64),  # Harbinger Skyriss
    (556, 23035, 23035, False, -87.61, 287.84, 26.5),  # Anzu
    (557, 22930, 22930, False, -235.563, -13.44, 17.066),  # Yor
    (560, 17848, 17848, False, 2172.76, 149.54, 87.981),  # Lieutenant Drake
    (560, 17862, 17862, False, 2058.77, 236.04, 63.92),  # Captain Skarloc
    (560, 18096, 18096, False, 2640.49, 696.15, 64.31),  # Epoch Hunter
    (564, 22856, 23420, True, 497.772, 184.166, 94.605),  # Reliquary of Souls
    (575, 26668, 26668, False, 296.632, -346.075, 90.631),  # Svala Sorrowgrave
    (580, 24850, 24892, False, 1704.22, 924.758, 53.161),  # Kalecgos
    (580, 25038, 25038, False, 1477.94, 643.22, 21.21),  # Felmyst, where Madrigosa falls
    (580, 25315, 25315, False, 1698.45, 628.03, 28.199),  # Kil'jaeden
    (580, 25741, 25840, False, 1816.25, 625.484, 69.604),  # M'uru
    (595, 26529, 26529, False, 2351.45, 1197.81, 130.45),  # Meathook
    (595, 26530, 26530, False, 2351.45, 1197.81, 130.45),  # Salramm the Fleshcrafter
    (595, 26532, 26532, False, 2451.809, 1112.901, 149.22),  # Chrono-Lord Epoch
    (595, 26533, 58630, False, 2298.25, 1500.56, 128.37),  # Mal'Ganis
    (599, 28234, 59046, True, 939.647, 375.489, 207.416),  # Tribunal of Ages
    (600, 26632, 61863, False, -236.826, -675.405, 131.948),  # The Prophet Tharon'ja
    (603, 32845, 64899, False, 2000.85, -204.335, 432.758),  # Hodir
    (603, 32865, 64985, False, 2131.02, -297.65, 438.331),  # Thorim
    (603, 32867, 65195, True, 1587.18, 121.027, 427.268),  # The Iron Council
    (603, 32871, 65184, False, 1632.668, -302.766, 417.321),  # Algalon the Observer
    (603, 32906, 65074, False, 2338.46, -52.326, 425.552),  # Freya
    (603, 33288, 33288, False, 1980.28, -25.587, 329.397),  # Yogg-Saron
    (604, 29307, 29573, False, 1672.96, 743.488, 143.338),  # Drakkari Colossus
    (604, 29932, 29932, False, 1642.712, 934.646, 107.205),  # Eck the Ferocious
    (608, 31134, 31134, False, 1930.281, 804.408, 52.411),  # Cyanigosa
    (631, 36948, 72959, True, -437.078, 2390.1, 191.233, 0, 0, -1),  # Icecrown Gunship Battle, where the Alliance boards
    (631, 36939, 72959, True, -437.447, 2032.51, 191.234, 1, 0, -1),  # ... and the Horde
    (631, 36789, 72706, False, 4203.65, 2483.89, 364.961),  # Valithria Dreamwalker
    (631, 36853, 36853, False, 4419.19, 2484.57, 203.385),  # Sindragosa
    (649, 34460, 68184, True, 526.5, 125.0, 394.55),  # Faction Champions, the middle of where they land
    (649, 34496, 34496, False, 545.5, 170.0, 395.14),  # Eydis Darkbane
    (649, 34497, 34496, False, 585.5, 170.0, 395.14),  # Fjola Lightbane
    (649, 34564, 34564, False, 785.9, 133.42, 142.612),  # Anub'arak
    (649, 34780, 34780, False, 563.673, 129.571, 395.14),  # Lord Jaraxxus
    (649, 34797, 34797, True, 563.93, 178.37, 394.49),  # Northrend Beasts
    (650, 34701, 68572, True, 748.309, 619.488, 411.172),  # Grand Champions
    (650, 34928, 68574, True, 746.67, 684.08, 412.5),  # Argent Champion
    (650, 35451, 68663, False, 751.003, 638.146, 411.57),  # The Black Knight
    (658, 36658, 36658, False, 1023.46, 159.12, 628.2),  # Scourgelord Tyrannus
    (668, 36954, 72830, False, 5552.77, 2262.57, 733.012),  # The Lich King, where the escape from him begins
]
# Places in no building part, as map -> DungeonMap id, min x, min y, max x, max y: the arena of the Trial
# of the Crusader, whose floor is an object that breaks.
EXTRA_REGIONS = {649: (94, 480.0, 40.0, 650.0, 240.0)}
CENTER, GRID = 32, 1600 / 3      # yards of a terrain grid, 16 chunks a side


def read_dbc(path):
    data = path.read_bytes()
    _, count, fields, size, _ = struct.unpack_from("<4s4I", data)
    rows = [struct.unpack_from(f"<{fields}i", data, 20 + i * size) for i in range(count)]
    return rows, data[20 + count * size:]


def as_float(value):
    return struct.unpack("<f", struct.pack("<i", value))[0]


def read_areas(path):
    """WorldMapArea id -> map, area, left, right, top, bottom, default floor, parent, name."""
    rows, strings = read_dbc(path)
    return {r[0]: (r[1], r[2], *map(as_float, r[4:8]), r[9], r[10],
                   strings[r[3]:strings.index(b"\0", r[3])].decode()) for r in rows}


def chunk_areas(folder, map_id, wanted):
    """The terrain chunks of a map in one of the wanted areas, as row -> columns."""
    rows = defaultdict(set)
    for path in sorted(folder.glob(f"{map_id:03d}????.map")):
        gx, gy = int(path.name[3:5]), int(path.name[5:7])
        data = path.read_bytes()
        offset = struct.unpack_from("<I", data, 12)[0]
        flags, area = struct.unpack_from("<HH", data, offset + 4)
        grid = [area] * 256 if flags & 1 else struct.unpack_from("<256H", data, offset + 8)
        for i, value in enumerate(grid):
            if value in wanted:
                rows[gx * 16 + i // 16].add(gy * 16 + i % 16)
    return rows


def runs(columns):
    out = []
    for column in sorted(columns):
        if out and out[-1] == column - 1:
            out[-1] = column
        else:
            out += [column, column]
    return out


def lua_box(map_id, box):
    return f"{map_id}," + ",".join(f"{v:.3f}" for v in box)


def cpp_box(box):
    return ", ".join(f"{v:.3f}f" for v in box)


def main():
    here = Path(__file__).resolve().parent
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--patch", required=True, help="a clone of WDM-patch")
    parser.add_argument("--maps", required=True, help="the server's maps folder")
    parser.add_argument("--out", default=str(here.parent / "Maps.lua"))
    parser.add_argument("--header", default=str(here.parents[2] / "src" / "QuestMapMaps.h"))
    args = parser.parse_args()

    stable = Path(args.patch) / "Stable" / "enUS" / "DBFilesClient"
    beta = Path(args.patch) / "Beta" / "enUS" / "DBFilesClient"
    areas = read_areas(beta / "WorldMapArea.dbc")
    known = read_areas(stable / "WorldMapArea.dbc")
    parents = {r[0]: r[2] for r in read_dbc(beta / "AreaTable.dbc")[0]}
    floors = read_dbc(stable / "DungeonMap.dbc")[0]
    chunks = read_dbc(stable / "DungeonMapChunk.dbc")[0]
    transforms = read_dbc(stable / "WorldMapTransforms.dbc")[0]
    buildings = read_dbc(beta / "WMOAreaTable.dbc")[0]

    def zone_of(area_id):
        while areas[area_id][1] >= CUSTOM_AREA:
            area_id = areas[area_id][7]
        return areas[area_id][1]

    lua_zones, lua_regions, lua_dungeons = [], [], []
    cpp_zones, cpp_zone_areas, cpp_caves, cpp_cave_groups = [], [], [], []
    for area_id in sorted(set(areas) - set(known)):
        map_id, area, *box, _, parent, name = areas[area_id]
        parent = {893: 462, 894: 464}.get(area_id, parent)  # Outland's have none in the patch
        cave = area_id > FIRST_CAVE
        if cave:
            zone = CAVE_ZONES.get(area_id) or zone_of(parent)
            while parent and areas[parent][1] >= CUSTOM_AREA:
                parent = areas[parent][7]
            cpp_caves.append(f"{{ {area_id}, {zone}, {map_id}, {cpp_box(box)} }}, // {name.strip('_0123456789')}")
            for row in buildings:
                if row[10] == area and row[3] >= 0:
                    cpp_cave_groups.append(f"{{ {area_id}, {row[1]}, {row[2]}, {row[3]} }},")
        else:
            zone = areas[parent][1] if parent else area
            cpp_zones.append(f"{{ {area_id}, {zone}, {map_id}, {cpp_box(box)} }}, // {name}")
            inside = sorted(a for a, p in parents.items() if p == area) if parent else []
            for sub in inside:
                cpp_zone_areas.append(f"{{ {area_id}, {sub} }},")
            if inside:
                rows = chunk_areas(Path(args.maps), map_id, set(inside))
                lua_regions.append(f"[{area_id}]={{" + ",".join(
                    f"[{row}]={{{','.join(map(str, runs(columns)))}}}" for row, columns in sorted(rows.items())) + "},")
        extra = (f",parent={parent}" if parent else "") + (",cave=true" if cave else "")
        lua_zones.append(f"[{area_id}]={{{lua_box(map_id, box)}{extra}}},")

    cpp_dungeons, cpp_floors, cpp_floor_groups, cpp_floor_regions = [], [], [], []
    by_map = defaultdict(list)
    for floor_id, map_id, floor, *box, _ in floors:
        right, left, bottom, top = map(as_float, box)
        by_map[map_id].append((floor_id, floor, (left, right, top, bottom)))
    for area_id, (map_id, area, *box, default, _, name) in sorted(known.items()):
        if map_id in CONTINENTS or map_id in BATTLEGROUNDS or map_id == EBON_HOLD:
            continue
        levels = by_map.get(map_id, [])
        terrain = not levels or default == TERRAIN
        cpp_dungeons.append(f"{{ {area_id}, {area}, {map_id}, {'true' if terrain else 'false'}, "
                            f"{cpp_box(box)} }}, // {name}")
        shown = {}
        if terrain:
            shown[0] = box
        for floor_id, floor, bounds in levels:
            cpp_floors.append(f"{{ {floor_id}, {area_id}, {floor}, {cpp_box(bounds)} }},")
            shown.setdefault(floor, bounds)
        for row in chunks:  # in the client's order, which decides between floors
            if row[3] in {level[0] for level in levels}:
                cpp_floor_groups.append(f"{{ {map_id}, {row[2]}, {row[3]}, {as_float(row[4]):.1f}f }},")
        if map_id in EXTRA_PARTS:
            part, floor_id = EXTRA_PARTS[map_id]
            cpp_floor_groups.append(f"{{ {map_id}, {part}, {floor_id}, -10000.0f }},")
        for row in transforms:
            if row[1] == map_id and row[9] in {level[0] for level in levels}:
                cpp_floor_regions.append(f"{{ {map_id}, {row[9]}, {cpp_box(map(as_float, row[2:6]))} }},")
        if map_id in EXTRA_REGIONS:
            floor_id, *box = EXTRA_REGIONS[map_id]
            cpp_floor_regions.append(f"{{ {map_id}, {floor_id}, {', '.join(f'{v:.3f}f' for v in box)} }},")
        lua_dungeons.append(f"[{area_id}]={{" + ",".join(
            f"[{floor}]={{{lua_box(map_id, bounds)}}}" for floor, bounds in sorted(shown.items())) + "},")

    Path(args.out).write_text("\n".join([
        "-- Generated by tools/generate_maps.py from Trimitor's WDM patch and the server's map files. Don't edit.",
        "-- Its starting zones and caves:",
        "-- [WorldMapArea id] = { map, world y left, y right, world x top, x bottom, parent = the zone map",
        "-- it is part of, cave = true for a cave }",
        "QuestMapSubMaps = {", *lua_zones, "}",
        "-- The ground of each starting zone, as its chunks of terrain (33.3 yards a side):",
        "-- [WorldMapArea id] = { [row] = { first column, last column, first, last, ... } }",
        "QuestMapSubMapGround = {", *lua_regions, "}",
        "-- The dungeons' maps; floor 0 is a map without floors.",
        "-- [WorldMapArea id] = { [floor] = { map, world y left, y right, world x top, x bottom } }",
        "QuestMapDungeons = {", *lua_dungeons, "}"]) + "\n", encoding="utf-8", newline="\n")

    def table(comment, kind, name, rows):
        return [f"        // {comment}", f"        constexpr {kind} {name}[] = {{", *("            " + r for r in rows),
                "        };", ""]

    Path(args.header).write_text("\n".join([
        "/*",
        " * mod-quest-map: the maps the server's own files lack.",
        " *",
        " * Generated by Addons/QuestMap/tools/generate_maps.py from Trimitor's WDM patch",
        " * (https://github.com/Trimitor/WDM-patch), which Project Reforged includes. Don't edit.",
        " */",
        "",
        "#ifndef MOD_QUEST_MAP_MAPS_H",
        "#define MOD_QUEST_MAP_MAPS_H",
        "",
        '#include "Define.h"',
        "",
        "namespace QuestMap",
        "{",
        "    namespace Maps",
        "    {",
        "        // Corners are world coordinates: left and right are world y, top and bottom world x.",
        "        struct Zone { uint32 id; uint32 zone; uint32 map; float left, right, top, bottom; };",
        "        struct ZoneArea { uint32 id; uint32 area; };",
        "        struct Building { uint32 id; int32 root; int32 set; int32 group; };",
        "        struct Dungeon { uint32 id; uint32 zone; uint32 map; bool terrain; float left, right, top, bottom; };",
        "        struct Floor { uint32 dungeonMap; uint32 id; uint32 floor; float left, right, top, bottom; };",
        "        struct FloorGroup { uint32 map; int32 group; uint32 dungeonMap; float minHeight; };",
        "        struct FloorRegion { uint32 map; uint32 dungeonMap; float minX, minY, maxX, maxY; };",
        "        struct BossPlace { uint32 entry; uint32 map; float x, y, z; };",
        "        struct UnlistedBoss { uint32 map; uint32 entry; };",
        "        // credit: the creature or spell of its encounter; named: goes by the encounter's name; team: the",
        "        // side it is for (2 = both); event: the game event it comes with; state: the boss state of the",
        "        // instance's script that tells it is over, where the credit doesn't.",
        "        struct ScriptBoss { uint32 map; uint32 entry; uint32 credit; bool named; float x, y, z;",
        "            uint8 team = 2; uint16 event = 0; int32 state = -1; };",
        "",
        *table("Starting zones and hidden zones: map id, the zone they are in to the server", "Zone", "ZONES", cpp_zones),
        *table("The areas a starting zone's map covers; a zone without any covers its whole zone", "ZoneArea",
               "ZONE_AREAS", cpp_zone_areas),
        *table("Caves, mines and dungeon entrances", "Zone", "CAVES", cpp_caves),
        *table("The parts of buildings (WMOAreaTable.dbc) each of those maps shows", "Building", "CAVE_BUILDINGS",
               cpp_cave_groups),
        *table("Dungeons and raids; terrain = the first map is not one of its floors", "Dungeon", "DUNGEONS", cpp_dungeons),
        *table("Their floors (DungeonMap.dbc)", "Floor", "FLOORS", cpp_floors),
        *table("The building parts each floor shows, from a height up (DungeonMapChunk.dbc)", "FloorGroup",
               "FLOOR_GROUPS", cpp_floor_groups),
        *table("The floor of what is in none of those, by place (WorldMapTransforms.dbc)", "FloorRegion",
               "FLOOR_REGIONS", cpp_floor_regions),
        *table("Where bosses are met that spawn somewhere else", "BossPlace", "BOSS_PLACES",
               [f"{{ {entry}, {place[0]}, {place[1]}f, {place[2]}f, {place[3]}f }}," for entry, place in BOSS_PLACES.items()]),
        *table("Bosses with a spawn but no encounter in DungeonEncounter.dbc", "UnlistedBoss", "UNLISTED_BOSSES",
               [f"{{ {map_id}, {entry} }}," for map_id, entry in UNLISTED_BOSSES]),
        *table("Bosses a script brings out: where, and what their encounter is credited by", "ScriptBoss", "SCRIPT_BOSSES",
               [f"{{ {map_id}, {entry}, {credit}, {str(named).lower()}, {x:.3f}f, {y:.3f}f, {z:.3f}f"
                + "".join(f", {value}" for value in rest) + " },"
                for map_id, entry, credit, named, x, y, z, *rest in SCRIPT_BOSSES])[:-1],
        "    }",
        "}",
        "",
        "#endif"]) + "\n", encoding="utf-8", newline="\n")

    print(f"{len(cpp_zones)} zones, {len(cpp_caves)} caves, {len(cpp_dungeons)} dungeons with {len(cpp_floors)} floors")


if __name__ == "__main__":
    main()
