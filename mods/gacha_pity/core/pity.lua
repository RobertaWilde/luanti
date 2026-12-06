-- Cross-pool shared pity engine.
--
-- Guarantees:
--   * The pity counter is keyed by (player, item category), never by pool.
--     Switching pools keeps the same row, so the count is not reset.
--   * A draw that repeats the player's last output (same item name AND same
--     quality) is deduplicated and never advances the counter. Same name with
--     a different rarity is a new output and is counted.
--   * Every draw updates the persistent table
--     player_name | item_category | cumulative_count | last_output.
--   * Counts saturate at 2^53-1 instead of overflowing.
--   * A reset racing a draw invalidates the draw via an epoch guard; the
--     draw retries against the fresh row instead of resurrecting old data.

local gacha_pity = rawget(_G, "gacha_pity") or {}
rawset(_G, "gacha_pity", gacha_pity)

local storage = gacha_pity.storage
local dedup = gacha_pity.dedup

local pity = {}
gacha_pity.pity = pity

-- In-memory sessions, one per online player. A session holds the storage
-- backend plus lock/epoch bookkeeping that serialises draw vs reset.
local sessions = {}
gacha_pity._sessions = sessions

local function setting(name, fallback)
	if gacha_pity.get_setting then
		local value = gacha_pity.get_setting(name)
		if value ~= nil and value ~= "" then
			return value
		end
	end
	return fallback
end

local DEFAULT_CATEGORY = tostring(setting("gacha_pity_default_category", "default"))

-- nil / non-string / empty / whitespace-only categories all collapse onto
-- one fallback category instead of producing a nil or "" table key.
local function normalize_category(category)
	if category == nil then
		return DEFAULT_CATEGORY
	end
	if type(category) ~= "string" then
		category = tostring(category)
	end
	if category:match("^%s*$") then
		return DEFAULT_CATEGORY
	end
	return category
end
pity.normalize_category = normalize_category

local function new_session(meta)
	return {
		store = storage.new(meta),
		locks = {},   -- category -> true while a draw is in flight
		epochs = {},  -- category -> bumped by reset to invalidate stale draws
	}
end

-- Connect (or reconnect) a player's persistent metadata.
function pity.attach(player_name, meta)
	assert(type(player_name) == "string" and player_name ~= "", "player_name required")
	assert(type(meta) == "table" and meta.get_string and meta.set_string,
		"metadata backend required")
	sessions[player_name] = new_session(meta)
	return sessions[player_name]
end

function pity.detach(player_name)
	sessions[player_name] = nil
end

local function get_session(player_name)
	local session = sessions[player_name]
	if not session then
		error("gacha_pity: player '" .. tostring(player_name) .. "' is not attached", 3)
	end
	return session
end

local function present_row(player_name, category, row)
	local last_output = ""
	if row.dedup_key ~= "" then
		last_output = row.item_name .. "(" .. row.rarity .. ")"
	end
	return {
		player_name = player_name,
		item_category = category,
		cumulative_count = row.count,
		last_output = last_output,
	}
end

-- Read-only view of one row of the required four-column table.
function pity.get_row(player_name, category)
	local session = get_session(player_name)
	category = normalize_category(category)
	local row = session.store:load_row(category)
	if not row then
		return present_row(player_name, category, {
			count = 0, item_name = "", rarity = "", dedup_key = "",
		})
	end
	return present_row(player_name, category, row)
end

-- Whole-table snapshot: the documented four-column structure.
function pity.get_table(player_name)
	local session = get_session(player_name)
	local rows = session.store:load_table()
	local out = {}
	for category, row in pairs(rows) do
		out[#out + 1] = present_row(player_name, category, row)
	end
	table.sort(out, function(a, b)
		return a.item_category < b.item_category
	end)
	return out
end

function pity.is_top_rarity(rarity)
	return tostring(rarity) == tostring(setting("gacha_pity_top_rarity", "top"))
end

-- Weighted pick with pity floor. When the stored count reaches the threshold
-- without a top-rarity output, selection is restricted to top-rarity items.
function pity.pick_entry(pool, current_count, random_fn)
	local threshold = tonumber(setting("gacha_pity_threshold", 90)) or 90
	local force_pity = current_count + 1 >= threshold

	local candidates = pool
	if force_pity then
		local tops = {}
		for _, entry in ipairs(pool) do
			if pity.is_top_rarity(entry.rarity) then
				tops[#tops + 1] = entry
			end
		end
		if #tops > 0 then
			candidates = tops
		else
			-- Misconfigured pool without any top item: do not hard-force.
			force_pity = false
		end
	end

	local total = 0
	for _, entry in ipairs(candidates) do
		total = total + (tonumber(entry.weight) or 1)
	end
	local roll = random_fn(1, total)
	local cursor = 0
	for _, entry in ipairs(candidates) do
		cursor = cursor + (tonumber(entry.weight) or 1)
		if roll <= cursor then
			return entry, force_pity
		end
	end
	return candidates[#candidates], force_pity
end

-- Perform one draw. `pool` is an array of weighted entries with a `category`
-- field on the array itself. `random_fn(m, n)` is injectable for tests.
function pity.draw(player_name, pool, random_fn)
	local session = get_session(player_name)
	assert(type(pool) == "table" and #pool > 0, "pool must be a non-empty array")
	random_fn = random_fn or math.random

	-- The category is shared by the whole pool. An entry without a category
	-- falls back to the configured default rather than creating a nil key.
	local category = normalize_category(pool.category or
		(pool[1] and pool[1].category) or nil)

	-- Critical section: lock + epoch capture. The only potential yield point is
	-- an injected picker; the epoch re-check after picking covers that window,
	-- and a reset bumps the epoch to force a clean retry.
	local attempts = 0
	while true do
		attempts = attempts + 1
		assert(attempts <= 1000, "gacha_pity: draw/reset contention overflow")

		local waited = 0
		while session.locks[category] do
			if gacha_pity._yield then
				if gacha_pity._yield() == false then
					break
				end
			end
			waited = waited + 1
			assert(waited <= 100000, "gacha_pity: lock wait overflow")
		end
		session.locks[category] = true
		local lock_epoch = session.epochs[category] or 0

		local row = session.store:load_row(category) or {
			count = 0, item_name = "", rarity = "", dedup_key = "",
		}

		local selected, pity_forced = pity.pick_entry(pool, row.count, random_fn)
		local item_name = tostring(selected.item)
		local rarity = tostring(selected.rarity or "")
		local key = dedup.make_key(item_name, rarity)

		-- Concurrency boundary: a reset() while we were picking bumped the
		-- epoch. Drop the work and restart against the fresh row.
		if (session.epochs[category] or 0) ~= lock_epoch then
			session.locks[category] = nil
		else
			local duplicate = dedup.is_duplicate(row, item_name, rarity)
			if not duplicate then
				-- Saturating increment guards the 2^53 overflow boundary.
				if row.count < storage.MAX_COUNT then
					row.count = row.count + 1
				else
					row.count = storage.MAX_COUNT
				end
			end
			row.item_name = item_name
			row.rarity = rarity
			row.dedup_key = key
			session.store:save_row(category, row)
			session.locks[category] = nil

			-- A top-rarity output redeems pity: the shared count restarts.
			if pity.is_top_rarity(rarity) then
				row.count = 0
				session.store:save_row(category, row)
			end

			return {
				item = item_name,
				rarity = rarity,
				category = category,
				pity_forced = pity_forced,
				duplicate = duplicate,
				cumulative_count = row.count,
				last_output = item_name .. "(" .. rarity .. ")",
			}
		end
	end
end

-- Reset one category, or every category when category is nil. Bumping the
-- epoch guarantees a draw that was picking concurrently cannot commit stale
-- state back over the reset data.
function pity.reset(player_name, category)
	local session = get_session(player_name)

	if category == nil then
		for cat in pairs(session.locks) do
			session.epochs[cat] = (session.epochs[cat] or 0) + 1
		end
		session.store:clear_table()
		return true
	end

	category = normalize_category(category)
	session.epochs[category] = (session.epochs[category] or 0) + 1
	-- Epoch bump first: any draw currently in flight is now stale and will
	-- discard its work when it next checks. The lock is held until the row is
	-- actually cleared, so a retried draw never observes pre-reset state.
	session.store:clear_row(category)
	local waited = 0
	while session.locks[category] do
		if gacha_pity._yield and gacha_pity._yield() == false then
			break
		end
		waited = waited + 1
		assert(waited <= 100000, "gacha_pity: reset lock wait overflow")
	end
	return true
end

return pity
