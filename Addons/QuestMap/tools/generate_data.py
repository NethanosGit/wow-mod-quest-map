#!/usr/bin/env python3
"""Builds QuestMap/Data.lua from the AzerothCore world database (read only).

Run again after changing quest givers or their paths on the server:

    python generate_data.py

All the geometry (map conversion, clipping, simplifying) happens here, so the addon only draws.
"""

import argparse
import math
import os
import struct
import subprocess
from pathlib import Path

CONTINENTS = (0, 1, 530, 571, 609)
MAP_W, MAP_H = 1002.0, 668.0      # WorldMapDetailFrame, in its own units
SIMPLIFY = 0.15                   # ... a point this close to the line through its neighbours goes
                                  # (small: the minimap shows far more detail than the map)
FOLLOW_LEADER = 0x200             # creature_formations.groupAI

GIVERS = ("(SELECT id FROM creature_queststarter "
          "UNION SELECT id FROM game_event_creature_quest) g")


def query(args, sql):
    out = subprocess.run(
        [args.mysql, f"-h{args.host}", f"-P{args.port}", f"-u{args.user}", "--batch",
         "--skip-column-names", "--default-character-set=utf8mb4", args.database, "-e", sql],
        env={**os.environ, "MYSQL_PWD": args.password},
        capture_output=True, check=True,
    ).stdout.decode("utf-8")
    return [line.split("\t") for line in out.splitlines() if line]


def f32(value):
    """Rounds to a C float, so pins land on the same 1/10000 as the server's."""
    return struct.unpack("f", struct.pack("f", value))[0]


def read_map_areas(path):
    """WorldMapArea.dbc rows of the continents: (id, map, left, right, top, bottom, zone).
    Zone 0 is a continent map itself."""
    data = Path(path).read_bytes()
    magic, rows, _, size, _ = struct.unpack_from("<4s4i", data)
    if magic != b"WDBC":
        raise SystemExit(f"{path} is not a DBC file")
    areas = []
    for i in range(rows):
        area_id, map_id, zone, _, left, right, top, bottom = struct.unpack_from("<4i4f", data, 20 + i * size)
        if left != right and top != bottom and map_id in CONTINENTS:
            areas.append((area_id, map_id, left, right, top, bottom, zone))
    return areas


def load_paths(args, wanted=GIVERS):
    """Every looping path of a quest giver spawn (or of the creatures `wanted` selects): (entry, name, map, spawn x, spawn y, points)."""
    spawns = query(args, f"""
        SELECT s.guid, s.entry, t.name, s.map, s.position_x + 0e0, s.position_y + 0e0,
               IF(s.MovementType = 2, COALESCE(IF(a.guid IS NULL, ta.path_id, a.path_id), 0), 0)
        FROM (SELECT guid, id AS entry, map, position_x, position_y, MovementType FROM creature
              UNION SELECT c.guid, m.entry, c.map, c.position_x, c.position_y, c.MovementType
              FROM creature c JOIN spawn_entry m ON m.spawnType = 0 AND m.spawnId = c.guid) s
        JOIN {wanted} ON g.id = s.entry
        JOIN creature_template t ON t.entry = s.entry
        LEFT JOIN creature_addon a ON a.guid = s.guid
        LEFT JOIN creature_template_addon ta ON ta.entry = s.entry
        WHERE s.map IN {CONTINENTS}""")

    waypoint_data = {}
    for path, x, y in query(args, "SELECT id, position_x + 0e0, position_y + 0e0 FROM waypoint_data ORDER BY id, point"):
        waypoint_data.setdefault(int(path), []).append((float(x), float(y)))
    script_waypoints = {}
    for path, x, y in query(args, "SELECT entry, position_x + 0e0, position_y + 0e0 FROM waypoints ORDER BY entry, pointid"):
        script_waypoints.setdefault(int(path), []).append((float(x), float(y)))

    # SmartAI "start waypoint path" with repeat set, on idle events: a patrol run by script.
    # Escorts and other one-off walks don't repeat and aren't drawn.
    scripted = {}
    for who, path in query(args, """
            SELECT entryorguid, action_param2 FROM smart_scripts
            WHERE source_type = 0 AND action_type = 53 AND action_param3 = 1
              AND event_type IN (1, 11, 25, 61)"""):
        scripted.setdefault(int(who), []).append(int(path))

    # Formation members walk along with their leader.
    followers = {}
    for member, leader_path, group_ai in query(args, """
            SELECT f.memberGUID, IF(l.MovementType = 2, COALESCE(IF(a.guid IS NULL, ta.path_id, a.path_id), 0), 0),
                   f.groupAI
            FROM creature_formations f
            JOIN creature l ON l.guid = f.leaderGUID
            LEFT JOIN creature_addon a ON a.guid = l.guid
            LEFT JOIN creature_template_addon ta ON ta.entry = l.id
            WHERE f.memberGUID <> f.leaderGUID"""):
        if int(group_ai) & FOLLOW_LEADER:
            followers[int(member)] = int(leader_path)

    result = []
    for guid, entry, name, map_id, x, y, path in spawns:
        guid, entry, path = int(guid), int(entry), int(path)
        routes = []
        if followers.get(guid) in waypoint_data:
            routes.append(waypoint_data[followers[guid]])
        elif path in waypoint_data:
            routes.append(waypoint_data[path])
        for script_path in scripted.get(-guid, scripted.get(entry, [])):
            if script_path in script_waypoints:
                routes.append(script_waypoints[script_path])
        for points in routes:
            if len(points) > 1:
                result.append((entry, name, int(map_id), float(x), float(y), points))
    return result


def clip(a, b):
    """The part of segment a-b inside the map (Liang-Barsky), or None."""
    t0, t1 = 0.0, 1.0
    dx, dy = b[0] - a[0], b[1] - a[1]
    for p, q in ((-dx, a[0]), (dx, MAP_W - a[0]), (-dy, a[1]), (dy, MAP_H - a[1])):
        if p == 0:
            if q < 0:
                return None
        else:
            t = q / p
            if p < 0:
                t0 = max(t0, t)
            else:
                t1 = min(t1, t)
    if t0 > t1:
        return None
    return ((a[0] + dx * t0, a[1] + dy * t0), (a[0] + dx * t1, a[1] + dy * t1))


def segment_distance(p, a, b):
    dx, dy = b[0] - a[0], b[1] - a[1]
    length = dx * dx + dy * dy
    t = max(0.0, min(1.0, ((p[0] - a[0]) * dx + (p[1] - a[1]) * dy) / length)) if length else 0.0
    return math.hypot(p[0] - a[0] - t * dx, p[1] - a[1] - t * dy)


def simplify(points):
    """Ramer-Douglas-Peucker."""
    if len(points) < 3:
        return points
    keep = {0, len(points) - 1}
    pending = [(0, len(points) - 1)]
    while pending:
        first, last = pending.pop()
        farthest, distance = None, SIMPLIFY
        for i in range(first + 1, last):
            d = segment_distance(points[i], points[first], points[last])
            if d > distance:
                farthest, distance = i, d
        if farthest is not None:
            keep.add(farthest)
            pending += [(first, farthest), (farthest, last)]
    return [points[i] for i in sorted(keep)]


def encode(points, area):
    """A looping world path as runs of map coordinates in 1/10000: "x,y,x,y;x,y,..."."""
    _, _, left, right, top, bottom, _ = area
    # World y runs right to left across a map, world x top to bottom.
    local = [((wy - left) / (right - left) * MAP_W, (wx - top) / (bottom - top) * MAP_H) for wx, wy in points]
    local = simplify(local + local[:1])  # the creature walks from the last point back to the first

    runs, run, drawn = [], [], set()
    for a, b in zip(local, local[1:]):
        part = clip(a, b)
        if part:
            a, b = [(round(x / MAP_W * 10000), round(y / MAP_H * 10000)) for x, y in part]
        # A segment walked back along is drawn once.
        if not part or a == b or (a, b) in drawn or (b, a) in drawn:
            run = []
            continue
        drawn.add((a, b))
        if not run or run[-1] != a:
            run = [a]
            runs.append(run)
        run.append(b)
    return ";".join(",".join(f"{x},{y}" for x, y in r) for r in runs)


def lua_string(text):
    return '"' + text.replace("\\", "\\\\").replace('"', '\\"') + '"'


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
    parser.add_argument("--out", default=str(here.parent / "Data.lua"))
    args = parser.parse_args()

    areas = read_map_areas(args.dbc)
    paths = load_paths(args)

    data = {}  # area -> pin key -> {(name, route)}
    for _, name, map_id, sx, sy, points in paths:
        for area in areas:
            area_id, area_map, left, right, top, bottom, zone = area
            if not zone or area_map != map_id:
                continue
            # The server's pin for this spawn (mod-quest-map, QuestMap.cpp Build()).
            x = f32(f32(f32(sy) - left) / f32(right - left))
            y = f32(f32(f32(sx) - top) / f32(bottom - top))
            if not (0 <= x <= 1 and 0 <= y <= 1):
                continue
            route = encode(points, area)
            if route:
                key = math.floor(f32(x * 10000) + 0.5) * 100000 + math.floor(f32(y * 10000) + 0.5)
                data.setdefault(area_id, {}).setdefault(key, set()).add((name, route))

    lines = ["-- Generated by tools/generate_data.py from the server's world database. Don't edit.",
             "-- [WorldMapArea id] = { [pin x * 100000 + pin y] = { name, route, name, route, ... } }",
             "QuestMapData = {"]
    for area_id in sorted(data):
        lines.append(f"[{area_id}]={{")
        for key in sorted(data[area_id]):
            values = ",".join(f"{lua_string(n)},{lua_string(r)}" for n, r in sorted(data[area_id][key]))
            lines.append(f"[{key}]={{{values}}},")
        lines.append("},")
    lines.append("}")
    lines.append("-- [WorldMapArea id] = { map, world y left, y right, world x top, x bottom }")
    lines.append("QuestMapAreas = {")
    for area_id, map_id, left, right, top, bottom, _ in areas:
        lines.append(f"[{area_id}]={{{map_id},{left:.3f},{right:.3f},{top:.3f},{bottom:.3f}}},")
    lines.append("}")
    Path(args.out).write_text("\n".join(lines) + "\n", encoding="utf-8", newline="\n")

    print(f"{len(paths)} paths of {len({p[0] for p in paths})} quest givers on {len(data)} zone maps "
          f"-> {args.out} ({Path(args.out).stat().st_size / 1024:.0f} KB)")


if __name__ == "__main__":
    main()
