-- Game-side glue for core.loot_attribution (see common/loot_attribution.lua).
-- Provides a default tracker that uses engine time and server settings so
-- games/mods can attribute loot without managing their own clock.

local function setting_number(name, default)
	return tonumber(core.settings:get(name)) or default
end

local default_tracker = core.loot_attribution.new({
	decay_half_life = setting_number("loot_attribution_decay_half_life", 30),
	protection_duration = setting_number("loot_attribution_protection_duration", 10),
})

core.loot_attribution.default = default_tracker

local function now()
	return core.get_us_time() / 1e6
end

local function is_online(name)
	return core.get_player_by_name(name) ~= nil
end

-- Record damage dealt by player `name` to the target identified by
-- `target_id` (e.g. a luaentity's name or a unique id assigned by the game).
function core.loot_attribution.record_damage(target_id, name, amount)
	default_tracker:record_damage(target_id, name, amount, now())
end

-- Settle ownership when the target dies. Returns the settlement table.
function core.loot_attribution.settle(target_id)
	return default_tracker:settle(target_id, now(), is_online)
end

-- Check whether player `name` may pick up the target's drops right now.
function core.loot_attribution.can_pickup(target_id, name)
	return default_tracker:can_pickup(target_id, name, now())
end

-- Get the recorded ownership disputes.
function core.loot_attribution.get_disputes()
	return default_tracker:get_disputes()
end
