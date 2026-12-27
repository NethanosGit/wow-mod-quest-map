-- Removes the dungeon and raid quest markers that data/sql/db-world adds. Run by hand on acore_world
-- (the server never applies data/sql/uninstall), then `.reload quest_poi` and log in again. The game's
-- own markers have ids below 200 and stay as they are.
DELETE FROM `quest_poi` WHERE `id` BETWEEN 200 AND 299;
DELETE FROM `quest_poi_points` WHERE `Idx1` BETWEEN 200 AND 299;
