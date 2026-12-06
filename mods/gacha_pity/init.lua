-- gacha_pity: cross-pool shared pity counters.
--
-- Persistent table (one row per player x item category):
--   player_name | item_category | cumulative_count | last_output
--
-- The counter is shared by every pool that draws from the same category, so
-- switching pools never resets progress. Repeated outputs of the exact same
-- item (name + quality) are deduplicated and never counted twice.

local modpath = minetest.get_modpath("gacha_pity")

dofile(modpath .. "/core/storage.lua")
dofile(modpath .. "/core/dedup.lua")
dofile(modpath .. "/core/pity.lua")
dofile(modpath .. "/api.lua")
dofile(modpath .. "/example_pools.lua")
