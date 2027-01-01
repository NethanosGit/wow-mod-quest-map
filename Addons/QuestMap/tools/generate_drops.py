#!/usr/bin/env python3
"""Builds QuestMap/Drops.lua, where the items that start a quest are looted on each zone map
(from creatures, objects, or containers found on either), and which rare creatures drop one, from
the AzerothCore world database (read only).

Run again after changing loot or those spawns on the server:

    python generate_drops.py
"""

import argparse
import math
from collections import defaultdict
from pathlib import Path

from generate_data import CONTINENTS, MAP_H, MAP_W, encode, load_paths, lua_string, query, read_map_areas

CREATURE, OBJECT = 1, 2      # a source's kind
LOOT_OBJECTS = (3, 25)       # gameobject_template.type: chest, fishing hole (loot id in Data1)
MAX_TYPES = 10               # an item from more creature (or object) names than this is a world drop
CLUSTER = 45.0               # spawns closer than this are outlined together (map units, 1002 x 668)
PAD = 12.0                   # the outline's distance from its spawns
MAX_CONTAINERS = 3           # containers inside containers followed this deep
QUEST_DISABLE = 1            # disables.sourceType
RARE_RANKS = (2, 4)          # creature_template.rank: rare elite, rare (the ones with a skull)


def load_loot(args, table):
    """loot id -> [(item, reference, chance, group, max count)]"""
    loot = defaultdict(list)
    for entry, item, reference, chance, group, count in query(args,
            f"SELECT Entry, Item, Reference, Chance, GroupId, MaxCount FROM {table}"):
        loot[int(entry)].append((int(item), int(reference), float(chance), int(group), int(count)))
    return loot


def chances(rows, references, seen=()):
    """item -> the chance one loot of these rows holds it."""
    # Rows of a group without a chance of their own share what the others leave.
    taken, equal = defaultdict(float), defaultdict(int)
    for _, _, chance, group, _ in rows:
        if group:
            taken[group] += abs(chance)
            equal[group] += chance == 0

    missing = {}  # item -> chance of not getting it
    for item, reference, chance, group, count in rows:
        chance = abs(chance)
        if group and chance == 0:
            chance = max(0.0, 100.0 - taken[group]) / equal[group]
        chance = min(chance, 100.0) / 100
        if reference:
            key = abs(reference)
            if key in seen:
                continue
            # A reference is rolled MaxCount times.
            for found, inner in chances(references.get(key, ()), references, seen + (key,)).items():
                whole = chance * (1 - (1 - inner) ** max(count, 1))
                missing[found] = missing.get(found, 1.0) * (1 - whole)
        else:
            missing[item] = missing.get(item, 1.0) * (1 - chance)
    return {item: 1 - miss for item, miss in missing.items() if miss < 1}


def hull(points):
    """The convex hull of the points (Andrew's monotone chain)."""
    points = sorted(set(points))

    def half(ordered):
        out = []
        for p in ordered:
            while len(out) > 1 and ((out[-1][0] - out[-2][0]) * (p[1] - out[-2][1])
                                    - (out[-1][1] - out[-2][1]) * (p[0] - out[-2][0])) <= 0:
                out.pop()
            out.append(p)
        return out[:-1]

    return half(points) + half(reversed(points))


def outline(points):
    """A closed path around the points, as "x,y,x,y,..." in 1/10000 of the map."""
    around = [(x + PAD * math.cos(i * math.pi / 6), y + PAD * math.sin(i * math.pi / 6))
              for x, y in points for i in range(12)]
    ring = []
    for x, y in hull(around):
        p = (round(min(max(x / MAP_W, 0), 1) * 10000), round(min(max(y / MAP_H, 0), 1) * 10000))
        if not ring or ring[-1] != p:
            ring.append(p)
    return ",".join(f"{x},{y}" for x, y in ring + ring[:1])


def clusters(points):
    """The points in groups, each point within CLUSTER of another of its group. Largest first."""
    left, result = set(points), []
    while left:
        group = [left.pop()]
        for p in group:  # grows while it is walked
            near = [q for q in left if math.dist(p, q) < CLUSTER]
            left.difference_update(near)
            group += near
        result.append(sorted(group))
    return sorted(result, key=lambda g: (-len(g), g))


def main():
    here = Path(__file__).resolve().parent
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--mysql", default=r"C:\Program Files\MySQL\MySQL Server 8.4\bin\mysql.exe")
    parser.add_argument("--host", default="127.0.0.1")
    parser.add_argument("--port", default="3306")
    parser.add_argument("--user", default="acore")
    parser.add_argument("--password", default="acore")
    parser.add_argument("--database", default="acore_world")
    parser.add_argument("--dbc", default=r"D:\Games\AzerothCore\Build\bin\RelWithDebInfo\Data\dbc\WorldMapArea.dbc")
    parser.add_argument("--max-types", type=int, default=MAX_TYPES,
                        help="leave out items looted from more creature or object names than this")
    parser.add_argument("--out", default=str(here.parent / "Drops.lua"))
    args = parser.parse_args()

    areas = [a for a in read_map_areas(args.dbc) if a[6]]

    names = {int(i): n for i, n in query(args, "SELECT entry, name FROM item_template")}
    starters = {int(i): int(q) for i, q in query(args, f"""
        SELECT i.entry, i.startquest FROM item_template i JOIN quest_template q ON q.ID = i.startquest
        WHERE i.startquest > 0 AND q.ID NOT IN
            (SELECT entry FROM disables WHERE sourceType = {QUEST_DISABLE})""")}

    titles = {int(q): (t, int(level)) for q, t, level in query(args,
        "SELECT ID, IFNULL(LogTitle, ''), QuestLevel FROM quest_template")}
    references = load_loot(args, "reference_loot_template")

    def holders(table):
        """item -> {loot id: chance}"""
        result = defaultdict(dict)
        for loot_id, rows in load_loot(args, table).items():
            for item, chance in chances(rows, references).items():
                result[item][loot_id] = chance
        return result

    in_creatures = holders("creature_loot_template")
    in_objects = holders("gameobject_loot_template")
    in_items = holders("item_loot_template")

    creatures = {}                      # entry -> (name, min level, max level, rank)
    creature_loot = defaultdict(list)   # loot id -> entries
    for entry, loot_id, name, low, high, rank in query(args,
            "SELECT entry, lootid, name, minlevel, maxlevel, `rank` FROM creature_template WHERE lootid > 0"):
        creatures[int(entry)] = (name, int(low), int(high), int(rank))
        creature_loot[int(loot_id)].append(int(entry))
    objects = {}                        # entry -> name
    object_loot = defaultdict(list)
    for entry, loot_id, name in query(args,
            f"SELECT entry, Data1, name FROM gameobject_template WHERE type IN {LOOT_OBJECTS} AND Data1 > 0"):
        objects[int(entry)] = name
        object_loot[int(loot_id)].append(int(entry))

    def sources(item, depth=0):
        """(kind, entry) -> (chance, container item or 0)"""
        found = {}

        def add(key, chance, via):
            if chance > found.get(key, (0, 0))[0]:
                found[key] = (chance, via)

        for kind, held, entries in ((CREATURE, in_creatures, creature_loot), (OBJECT, in_objects, object_loot)):
            for loot_id, chance in held.get(item, {}).items():
                for entry in entries.get(loot_id, ()):
                    add((kind, entry), chance, 0)
        if depth < MAX_CONTAINERS:
            for container, chance in in_items.get(item, {}).items():
                if container != item:
                    for key, (outer, _) in sources(container, depth + 1).items():
                        add(key, outer * chance, container)
        return found

    # Spawns only a game event brings out are left out.
    spawns = defaultdict(list)          # (kind, entry) -> [(map, x, y)]
    for kind, sql in (
            (CREATURE, f"""
                SELECT s.entry, s.map, s.position_x + 0e0, s.position_y + 0e0
                FROM (SELECT guid, id AS entry, map, position_x, position_y FROM creature
                      UNION SELECT c.guid, m.entry, c.map, c.position_x, c.position_y
                      FROM creature c JOIN spawn_entry m ON m.spawnType = 0 AND m.spawnId = c.guid) s
                WHERE s.map IN {CONTINENTS} AND s.guid NOT IN
                    (SELECT guid FROM game_event_creature WHERE eventEntry > 0)"""),
            (OBJECT, f"""
                SELECT id, map, position_x + 0e0, position_y + 0e0 FROM gameobject
                WHERE map IN {CONTINENTS} AND guid NOT IN
                    (SELECT guid FROM game_event_gameobject WHERE eventEntry > 0)""")):
        for entry, map_id, x, y in query(args, sql):
            spawns[(kind, int(entry))].append((int(map_id), float(x), float(y)))

    quests = defaultdict(dict)          # quest -> (kind, entry) -> (chance, container, item)
    for item, quest in sorted(starters.items()):
        for key, (chance, via) in sources(item).items():
            if chance > quests[quest].get(key, (0,))[0]:
                quests[quest][key] = (chance, via, item)

    world_drops, nowhere = set(), set()
    for quest, found in quests.items():
        for kind, table in ((CREATURE, creatures), (OBJECT, objects)):
            keys = [k for k in found if k[0] == kind]
            if len({table[k[1]] if kind == OBJECT else table[k[1]][0] for k in keys}) > args.max_types:
                world_drops.add(quest)
                for key in keys:
                    del found[key]

    wanted = sorted({entry for found in quests.values() for kind, entry in found if kind == CREATURE})
    routes = defaultdict(list)          # (entry, spawn x, spawn y) -> paths
    selected = f"(SELECT entry AS id FROM creature_template WHERE entry IN ({','.join(map(str, wanted))})) g"
    for entry, _, _, x, y, points in load_paths(args, selected):
        routes[(entry, x, y)].append(points)

    places = defaultdict(list)          # area -> Lua rows
    placed, total_paths = set(), 0
    for quest, found in sorted(quests.items()):
        for area in areas:
            area_id, area_map, left, right, top, bottom, _ = area
            points, here_sources, walkers = [], [], []
            for key, (chance, via, item) in sorted(found.items()):
                inside = []
                for map_id, wx, wy in spawns.get(key, ()):
                    if map_id != area_map:
                        continue
                    # World y runs right to left across a map, world x top to bottom.
                    x, y = (wy - left) / (right - left), (wx - top) / (bottom - top)
                    if 0 <= x <= 1 and 0 <= y <= 1:
                        inside.append((x * MAP_W, y * MAP_H))
                        if key[0] == CREATURE:
                            walkers += routes.get((key[1], wx, wy), [])
                if inside:
                    points += inside
                    if key[0] == CREATURE:
                        name, low, high, rank = creatures[key[1]]
                    else:
                        name, low, high, rank = objects[key[1]], 0, 0, 0
                    here_sources.append((chance, key[0], name, low, high, rank, names[via] if via else "", item))
            if not points:
                continue

            groups = clusters(points)
            main_group = groups[0]
            cx = sum(p[0] for p in main_group) / len(main_group)
            cy = sum(p[1] for p in main_group) / len(main_group)
            x, y = min(main_group, key=lambda p: math.dist(p, (cx, cy)))
            if len(points) > 1:
                paths = sorted(outline(g) for g in groups)
            else:
                # A lone creature that patrols shows where it walks, as a moving quest giver does.
                paths = sorted({r for r in (encode(p, area) for p in walkers) if r})
            total_paths += len(paths)

            listed = {}                 # one line for the entries sharing a name
            for chance, kind, name, low, high, rank, via, item in here_sources:
                key = (kind, name, via)
                old = listed.get(key)
                if old:
                    chance, low, high, rank = max(chance, old[0]), min(low, old[1]), max(high, old[2]), max(rank, old[3])
                listed[key] = (chance, low, high, rank)
            lines = ",".join(
                f"{{{kind},{lua_string(name)},{low},{high},{rank},{round(chance * 100, 2):g},{lua_string(via)}}}"
                for (kind, name, via), (chance, low, high, rank)
                in sorted(listed.items(), key=lambda e: (-e[1][0], e[0])))
            item = max(here_sources)[7]
            row = [str(quest), lua_string(names[item]), str(round(x / MAP_W * 10000)), str(round(y / MAP_H * 10000)),
                   "{" + lines + "}", *map(lua_string, paths)]
            places[area_id].append("{" + ",".join(row) + "},")
            placed.add(quest)

    nowhere = set(quests) - placed - world_drops

    out = ["-- Generated by tools/generate_drops.py from the server's world database. Don't edit.",
           "-- [WorldMapArea id] = { { quest, item, x, y in 1/10000, sources, path, path, ... }, ... }",
           "-- source: { 1 creature or 2 object, name, min level, max level, creature rank, chance in %,",
           "--           the container it's inside or \"\" }",
           "QuestMapDrops = {"]
    for area_id in sorted(places):
        out.append(f"[{area_id}]={{")
        out += places[area_id]
        out.append("},")
    out.append("}")

    rares = defaultdict(list)           # rare creature -> the quests its loot starts
    for quest, found in sorted(quests.items()):
        for (kind, entry), (chance, _, _) in sorted(found.items()):
            if quest in placed and kind == CREATURE and creatures[entry][3] in RARE_RANKS:
                title, level = titles[quest]
                rares[entry].append(f"{{{quest},{lua_string(title)},{level},{round(chance * 100, 2):g}}}")
    out.append("-- [rare creature entry] = { { quest, English title, level, chance in % }, ... }")
    out.append("QuestMapRareQuests = {")
    out += [f"[{entry}]={{{','.join(rares[entry])}}}," for entry in sorted(rares)]
    out.append("}")
    Path(args.out).write_text("\n".join(out) + "\n", encoding="utf-8", newline="\n")

    total = sum(len(p) for p in places.values())
    print(f"{len(placed)} quests, {total} map icons, {total_paths} paths on {len(places)} zone maps -> {args.out} "
          f"({Path(args.out).stat().st_size / 1024:.0f} KB)")
    print(f"left out: {len(world_drops - placed)} world drops, {len(nowhere)} looted only where no zone map shows "
          f"(instances, game events, scripted spawns)")


if __name__ == "__main__":
    main()
