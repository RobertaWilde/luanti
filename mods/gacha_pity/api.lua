-- Public Lua API and Luanti lifecycle hooks.

local gacha_pity = rawget(_G, "gacha_pity") or {}
rawset(_G, "gacha_pity", gacha_pity)

local pity = gacha_pity.pity

local MINETEST_AVAILABLE = rawget(_G, "minetest") ~= nil

-- Setting access is indirected so the standalone test harness can override it.
if not gacha_pity.get_setting then
	function gacha_pity.get_setting(name)
		if MINETEST_AVAILABLE then
			return minetest.settings:get(name)
		end
		return nil
	end
end

-- Registry of named pools: { [name] = { category=..., {item=, rarity=, weight=} ... } }
local pools = {}
gacha_pity._pools = pools

-- gacha_pity.register_pool(name, category, entries)
-- entries: { { item = "mod:id", rarity = "top", weight = 10 }, ... }
function gacha_pity.register_pool(name, category, entries)
	assert(type(name) == "string" and name ~= "", "pool name required")
	assert(type(entries) == "table" and #entries > 0, "pool entries required")
	local pool = { category = category }
	for index, entry in ipairs(entries) do
		assert(type(entry.item) == "string" and entry.item ~= "",
			("entry %d of pool %q needs an item"):format(index, name))
		pool[index] = {
			item = entry.item,
			rarity = entry.rarity or "",
			weight = math.max(1, tonumber(entry.weight) or 1),
			category = entry.category or category,
		}
	end
	pools[name] = pool
	return pool
end

local function player_name_from_ref(player_or_name)
	if type(player_or_name) == "string" then
		return player_or_name
	end
	if type(player_or_name) == "table" and player_or_name.get_player_name then
		return player_or_name:get_player_name()
	end
	error("gacha_pity: expected player name or ObjectRef", 3)
end
gacha_pity._player_name_from_ref = player_name_from_ref

-- gacha_pity.draw(player, pool_name) -> result table, or nil, error_string
function gacha_pity.draw(player_or_name, pool_name, random_fn)
	local player_name = player_name_from_ref(player_or_name)
	local pool = pools[pool_name]
	if not pool then
		return nil, "unknown pool: " .. tostring(pool_name)
	end
	local ok, result = pcall(pity.draw, player_name, pool, random_fn)
	if not ok then
		return nil, result
	end
	return result
end

-- gacha_pity.reset(player [, category])
function gacha_pity.reset(player_or_name, category)
	local player_name = player_name_from_ref(player_or_name)
	return pity.reset(player_name, category)
end

-- gacha_pity.get_table(player) -> array of the four documented columns.
function gacha_pity.get_table(player_or_name)
	local player_name = player_name_from_ref(player_or_name)
	return pity.get_table(player_name)
end

function gacha_pity.get_row(player_or_name, category)
	local player_name = player_name_from_ref(player_or_name)
	return pity.get_row(player_name, category)
end

if MINETEST_AVAILABLE then
	-- Attach every joining player's persistent metadata.
	minetest.register_on_joinplayer(function(player)
		pity.attach(player:get_player_name(), player:get_meta())
	end)

	minetest.register_on_leaveplayer(function(player)
		pity.detach(player:get_player_name())
	end)

	-- Singleplayer and "host" sessions never fire joinplayer for the initial
	-- player in some launch paths; cover already-online players on load.
	minetest.register_on_mods_loaded(function()
		for _, player in ipairs(minetest.get_connected_players()) do
			if player.is_player and player:is_player() then
				pity.attach(player:get_player_name(), player:get_meta())
			end
		end
	end)

	local function require_attached(name)
		if not gacha_pity._sessions[name] then
			local player = minetest.get_player_by_name(name)
			if player then
				pity.attach(name, player:get_meta())
			end
		end
		return gacha_pity._sessions[name] ~= nil
	end

	minetest.register_chatcommand("gacha_draw", {
		params = "<pool>",
		description = "Draw once from a gacha pool (shared cross-pool pity)",
		func = function(name, param)
			if not require_attached(name) then
				return false, "player metadata unavailable"
			end
			local result, err = gacha_pity.draw(name, param:match("^%s*(%S+)"))
			if not result then
				return false, err
			end
			return true, ("%s [%s] count=%d%s%s"):format(
				result.item, result.rarity ~= "" and result.rarity or "-",
				result.cumulative_count,
				result.pity_forced and " (pity!)" or "",
				result.duplicate and " (dup, not counted)" or "")
		end,
	})

	minetest.register_chatcommand("gacha_table", {
		description = "Show the player-category pity table",
		func = function(name)
			if not require_attached(name) then
				return false, "player metadata unavailable"
			end
			local rows = gacha_pity.get_table(name)
			if #rows == 0 then
				return true, "(empty)"
			end
	local lines = { "player | category | cumulative_count | last_output" }
			for _, row in ipairs(rows) do
				lines[#lines + 1] = ("%s | %s | %d | %s"):format(
					row.player_name, row.item_category,
					row.cumulative_count, row.last_output ~= "" and row.last_output or "-")
			end
			return true, table.concat(lines, "\n")
		end,
	})

	minetest.register_chatcommand("gacha_reset", {
		params = "[category]",
		description = "Reset pity for one category, or all when omitted",
		func = function(name, param)
			if not require_attached(name) then
				return false, "player metadata unavailable"
			end
			local category = param:match("^%s*(%S+)")
			gacha_pity.reset(name, category)
			return true, category and ("reset category " .. category) or "reset all categories"
		end,
	})
end

return gacha_pity
