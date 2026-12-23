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
               [f"{{ {entry}, {place[0]}, {place[1]}f, {place[2]}f, {place[3]}f }}," for entry, place in BOSS_PLACES.items()])[:-1],
        "    }",
        "}",
        "",
        "#endif"]) + "\n", encoding="utf-8", newline="\n")

    print(f"{len(cpp_zones)} zones, {len(cpp_caves)} caves, {len(cpp_dungeons)} dungeons with {len(cpp_floors)} floors")


if __name__ == "__main__":
    main()
