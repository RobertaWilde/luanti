-- Standalone test harness (no Luanti runtime required).
-- Run with any Lua 5.1 / LuaJIT interpreter:
--   lua tests/harness.lua

local ROOT = arg and arg[0] and arg[0]:match("^(.*)/[^/]+$") or "tests"
if ROOT == "" then ROOT = "." end
local MOD = ROOT:match("(.*)/tests$") or ROOT

package.path = MOD .. "/?.lua;" .. MOD .. "/?/init.lua;" .. package.path

-- ---- Minimal environment ------------------------------------------------

local settings = {
	gacha_pity_threshold = "90",
	gacha_pity_top_rarity = "top",
	gacha_pity_default_category = "default",
}

-- In-memory PlayerMetaRef mock: get_string / set_string semantics.
local function make_meta()
	local kv = {}
	return {
		get_string = function(_, key)
			return kv[key] or ""
		end,
		set_string = function(_, key, value)
			if value == nil or value == "" then
				kv[key] = nil
			else
				kv[key] = value
			end
		end,
		_kv = kv,
	}
end

-- Deterministic PRNG so tests are reproducible.
local function seeded_random(seed)
	local state = seed
	return function(_, n)
		state = (state * 1103515245 + 12345) % 2147483648
		return (state % n) + 1
	end
end

local gacha_pity = {}
rawset(_G, "gacha_pity", gacha_pity)
gacha_pity.get_setting = function(name) return settings[name] end
-- No coroutine yields in tests; spin loops must terminate.
gacha_pity._yield = function() return false end

dofile(MOD .. "/core/storage.lua")
dofile(MOD .. "/core/dedup.lua")
dofile(MOD .. "/core/pity.lua")
dofile(MOD .. "/api.lua")

local pity = gacha_pity.pity
local storage = gacha_pity.storage
local api = gacha_pity

-- ---- Tiny test framework -------------------------------------------------

local passed, failed = 0, 0
local function check(name, condition, detail)
	if condition then
		passed = passed + 1
		print(("  ok - %s"):format(name))
	else
		failed = failed + 1
		print(("  FAIL - %s%s"):format(name, detail and (" :: " .. detail) or ""))
	end
end

local function section(title)
	print(("\n[%s]"):format(title))
end

-- ---- Fixtures ------------------------------------------------------------

api.register_pool("pool_a", "weapon", {
	{ item = "m:sword",  rarity = "top",    weight = 1 },
	{ item = "m:bow",    rarity = "rare",   weight = 10 },
	{ item = "m:dagger", rarity = "common", weight = 89 },
})

api.register_pool("pool_b", "weapon", {
	{ item = "m:spear",  rarity = "top",    weight = 1 },
	{ item = "m:bow",    rarity = "rare",   weight = 10 },
	{ item = "m:dagger", rarity = "common", weight = 89 },
})

-- All-common pools let the counter climb without triggering pity payout.
api.register_pool("commons_a", "weapon", {
	{ item = "m:scrap_a", rarity = "common", weight = 10 },
	{ item = "m:scrap_b", rarity = "common", weight = 10 },
	{ item = "m:scrap_c", rarity = "common", weight = 10 },
})
api.register_pool("commons_b", "weapon", {
	{ item = "m:junk_a", rarity = "common", weight = 10 },
	{ item = "m:junk_b", rarity = "common", weight = 10 },
	{ item = "m:junk_c", rarity = "common", weight = 10 },
})

api.register_pool("no_category", nil, {
	{ item = "m:mystery", rarity = "common", weight = 100 },
})

local meta = make_meta()
pity.attach("alice", meta)

-- ---- 1. Cross-pool shared counter ---------------------------------------

section("cross-pool shared counter")

-- Force the common item so draws are predictable and non-top.
local function common_pick(_, n) return n end

-- Rotate through every pool entry so consecutive draws are distinct items
-- and the pity counter accumulates instead of being deduplicated.
local function make_rotating(size)
	local cursor = 0
	return function(_, _)
		cursor = (cursor % size) + 1
		return cursor
	end
end

-- Picker that selects a specific pool entry by array index. It converts the
-- desired index into the weighted roll value that pick_entry will accept.
local function pick_index(index)
	local cursor = index - 1
	-- All accumulation-test pools have 3 entries of equal weight.
	return function(_, total_weight)
		local wanted = (cursor % 3) + 1
		cursor = wanted
		local unit = total_weight / 3
		return math.floor(unit * (wanted - 1) + 1)
	end
end

local r1 = api.draw("alice", "pool_a", common_pick)
local r2 = api.draw("alice", "commons_b", pick_index(2))
check("first draw counts", r1.cumulative_count == 1, tostring(r1.cumulative_count))
check("pool switch does not reset", r2.cumulative_count == 2, tostring(r2.cumulative_count))

local row = api.get_row("alice", "weapon")
check("table row: player column", row.player_name == "alice")
check("table row: category column", row.item_category == "weapon")
check("table row: cumulative column", row.cumulative_count == 2)
check("table row: last_output column", row.last_output == "m:junk_b(common)",
	tostring(row.last_output))

local snapshot = api.get_table("alice")
check("snapshot has four columns",
	snapshot[1].player_name and snapshot[1].item_category and
	snapshot[1].cumulative_count and snapshot[1].last_output ~= nil)

-- Persistence survives detach/reattach (simulates relog).
pity.detach("alice")
pity.attach("alice", meta)
local before_relog = api.get_row("alice", "weapon").cumulative_count
local r3 = api.draw("alice", "commons_a", pick_index(3))
check("counter persists across relog",
	r3.cumulative_count == before_relog + 1,
	("before=%d after=%d"):format(before_relog, r3.cumulative_count))

-- ---- 2. De-duplication ---------------------------------------------------

section("dedup: same item across pools never double-counts")

local meta2 = make_meta()
pity.attach("bob", meta2)

-- A single-item pool guarantees the same output every draw.
api.register_pool("same_x", "weapon", {
	{ item = "m:bow", rarity = "rare", weight = 1 },
})
api.register_pool("same_y", "weapon", {
	{ item = "m:bow", rarity = "rare", weight = 1 },
})

local d1 = api.draw("bob", "same_x", common_pick)
local d2 = api.draw("bob", "same_y", common_pick)
local d3 = api.draw("bob", "same_x", common_pick)
check("first unique output counted", d1.cumulative_count == 1 and d1.duplicate == false)
check("repeat in another pool flagged duplicate", d2.duplicate == true)
check("duplicate does not advance counter", d2.cumulative_count == 1)
check("third repeat still 1", d3.cumulative_count == 1, tostring(d3.cumulative_count))

-- ---- 3. Same name, different quality ------------------------------------

section("same name, different rarity is a distinct item")

local meta3 = make_meta()
pity.attach("carol", meta3)
api.register_pool("split", "weapon", {
	{ item = "m:bow", rarity = "rare",   weight = 1 },
	{ item = "m:bow", rarity = "common", weight = 1 },
})

local s1 = api.draw("carol", "split", function(_, n) return 1 end)
local s2 = api.draw("carol", "split", function(_, n) return n end)
check("different rarity not a duplicate", s1.duplicate == false and s2.duplicate == false,
	("s1=%s s2=%s"):format(s1.rarity, s2.rarity))
check("both draws counted", s2.cumulative_count == 2, tostring(s2.cumulative_count))

-- ---- 4. Empty / nil category --------------------------------------------

section("empty category fallback")

local meta4 = make_meta()
pity.attach("dave", meta4)
local e1 = api.draw("dave", "no_category", common_pick)
check("nil category uses fallback", e1.category == "default")
check("empty-category row stored", api.get_row("dave", "").item_category == "default")
check("empty-category row has count 1", api.get_row("dave", "").cumulative_count == 1)

-- Two distinct items must exist before a second draw can be counted; build a
-- second pool on the fallback category to prove accumulation.
api.register_pool("no_category_b", "  ", {
	{ item = "m:other", rarity = "common", weight = 100 },
})
local e2 = api.draw("dave", "no_category_b", common_pick)
check("fallback row accumulates across pools", e2.cumulative_count == 2,
	tostring(e2.cumulative_count))
check("whitespace category equals fallback", e2.category == "default")

-- ---- 5. Count overflow / saturation -------------------------------------

section("counter saturation at 2^53-1")

local meta5 = make_meta()
pity.attach("erin", meta5)
api.register_pool("sat", "weapon", {
	{ item = "m:a", rarity = "common", weight = 1 },
})
-- Inject an already-saturated row by writing through the storage layer.
local session = gacha_pity._sessions.erin
session.store:save_row("weapon", {
	count = storage.MAX_COUNT, item_name = "m:a", rarity = "common",
	dedup_key = gacha_pity.dedup.make_key("m:a", "common"),
})
-- A different item triggers a real increment attempt at the ceiling.
api.register_pool("sat2", "weapon", {
	{ item = "m:b", rarity = "common", weight = 1 },
})
local sat = api.draw("erin", "sat2", common_pick)
check("saturated count does not overflow",
	sat.cumulative_count == storage.MAX_COUNT, tostring(sat.cumulative_count))
check("saturated value still exact integer",
	math.floor(sat.cumulative_count) == sat.cumulative_count)

-- Encoder clamps malformed/larger values too.
local huge = storage.MAX_COUNT * 2 -- intentionally beyond every exact integer
local clamped = storage.decode_row(storage.encode_row({
	count = huge, item_name = "x", rarity = "y", dedup_key = "k",
}))
check("encode clamps above ceiling", clamped.count == storage.MAX_COUNT)
local repaired = storage.decode_row(storage.encode_row({
	count = 0 / 0, item_name = "x", rarity = "y", dedup_key = "k",
}))
check("encode repairs NaN to 0", repaired.count == 0)

-- ---- 6. Draw vs reset concurrency ---------------------------------------

section("draw/reset concurrency via epoch guard")

local meta6 = make_meta()
pity.attach("frank", meta6)
for i = 1, 5 do
	api.draw("frank", i % 2 == 0 and "commons_b" or "commons_a", pick_index(i % 3 + 1))
end
check("pre-reset count is 5", api.get_row("frank", "weapon").cumulative_count == 5,
	tostring(api.get_row("frank", "weapon").cumulative_count))

-- Simulate a draw that yields mid-flight, then a reset lands before commit.
local frank = gacha_pity._sessions.frank
frank.locks.weapon = true
local epoch = frank.epochs.weapon or 0
pity.reset("frank", "weapon")
check("reset bumps epoch", (frank.epochs.weapon or 0) == epoch + 1)
check("reset cleared the row", next(meta6._kv) == nil)
frank.locks.weapon = nil

-- The next ordinary draw must start from zero, proving no stale resurrect.
local after = api.draw("frank", "pool_a", common_pick)
check("post-reset draw starts at 1", after.cumulative_count == 1,
	tostring(after.cumulative_count))

-- Full reset path.
api.draw("frank", "commons_a", pick_index(1))
api.register_pool("mount", "mount", { { item = "m:g", rarity = "common", weight = 1 } })
api.draw("frank", "mount", common_pick)
api.reset("frank")
check("full reset empties every row", #api.get_table("frank") == 0)
local fresh = api.draw("frank", "commons_a", pick_index(2))
check("fresh draw after full reset", fresh.cumulative_count == 1)

-- ---- 7. Pity floor -------------------------------------------------------

section("true coroutine concurrency: reset invalidates in-flight draw")

-- Two real Luanti coroutines share one session. The draw yields inside its
-- picker, the reset coroutine bumps the epoch, and the draw must retry from
-- the freshly reset row instead of writing stale state.
local meta8 = make_meta()
pity.attach("hank", meta8)
api.register_pool("race", "weapon", {
	{ item = "m:race_a", rarity = "common", weight = 5 },
	{ item = "m:race_b", rarity = "common", weight = 5 },
	{ item = "m:race_c", rarity = "common", weight = 5 },
})
for i = 1, 10 do
	api.draw("hank", "commons_a", pick_index(i))
end
check("seed count before race is 10",
	api.get_row("hank", "weapon").cumulative_count == 10)

local draw_result, draw_error
local pick_yielded = false
local draw_co = coroutine.create(function()
	-- Picker yields once, imitating an async mod inside the critical section.
	draw_result = pity.draw("hank", api._pools.race, function(_, n)
		if not pick_yielded then
			pick_yielded = true
			coroutine.yield("picking")
		end
		return n
	end)
end)

-- _yield is invoked by the lock-spin loop; route it through the scheduler.
local resume_target
gacha_pity._yield = function()
	if resume_target and coroutine.status(resume_target) == "suspended" then
		local ok, err = coroutine.resume(resume_target)
		if not ok then
			error(err)
		end
	end
	return true
end

local ok1, phase1 = coroutine.resume(draw_co)
check("draw coroutine yields inside picker", ok1 and phase1 == "picking")

-- While the draw is suspended mid-flight, reset the category.
-- The reset blocks on the lock; its wait hook resumes the draw so the draw
-- reaches the epoch check, discards its stale work and releases the lock.
resume_target = draw_co
local reset_co = coroutine.create(function()
	-- Engine entry point: the public api.reset wrapper uses pcall, which
	-- cannot cross a yield on Lua 5.1; cooperative scheduling needs the raw
	-- function (production Luanti uses the same direct call stack).
	pity.reset("hank", "weapon")
end)
local reset_ok, reset_err = coroutine.resume(reset_co)
check("reset coroutine completed via cooperative scheduling",
	reset_ok and coroutine.status(reset_co) == "dead", tostring(reset_err))
-- The stale draw's retry commits exactly one fresh draw after the clear, so
-- the observable end state is count 1 (never the pre-reset 10).
check("reset discarded all pre-reset progress",
	api.get_row("hank", "weapon").cumulative_count == 1 and
	draw_result.cumulative_count == 1)

-- The reset's wait hook already resumed the draw: its stale epoch forced a
-- retry, so by now the coroutine has drained against the fresh row.
check("draw coroutine finished after epoch retry",
	coroutine.status(draw_co) == "dead")
check("retried draw counted once on the fresh row",
	draw_result and draw_result.cumulative_count == 1, "no result")
check("no stale resurrection of the old count",
	api.get_row("hank", "weapon").cumulative_count == 1)
gacha_pity._yield = function() return false end

-- Lock ordering: two draws on the same category serialise rather than
-- interleave their read-modify-write cycles.
local interleaved = 0
local co_a = coroutine.create(function()
	pity.draw("hank", api._pools.race, function(_, n)
		interleaved = interleaved + 1
		coroutine.yield()
		return n
	end)
end)
local co_b = coroutine.create(function()
	pity.draw("hank", api._pools.race, function(_, n)
		interleaved = interleaved + 1
		return 1
	end)
end)
coroutine.resume(co_a) -- takes the lock, yields in picker
resume_target = co_a
local ok_b, err_b = coroutine.resume(co_b) -- spins, hook drains co_a, then runs
check("serialised second draw completed", ok_b and coroutine.status(co_b) == "dead",
	tostring(err_b))
check("both critical sections ran exactly once", interleaved == 2,
	tostring(interleaved))
gacha_pity._yield = function() return false end

section("pity guarantee at threshold")

local meta7 = make_meta()
pity.attach("gina", meta7)
-- Distinct common-only items let the counter climb without dedup or payout.
api.register_pool("pity_commons", "relic", {
	{ item = "m:junk_a", rarity = "common", weight = 1000 },
	{ item = "m:junk_b", rarity = "common", weight = 1000 },
	{ item = "m:junk_c", rarity = "common", weight = 1000 },
})
for i = 1, 89 do
	api.draw("gina", "pity_commons", pick_index(i))
end
check("89 common draws counted",
	api.get_row("gina", "relic").cumulative_count == 89,
	tostring(api.get_row("gina", "relic").cumulative_count))

api.register_pool("pitypool", "relic", {
	{ item = "m:junk",  rarity = "common", weight = 1000 },
	{ item = "m:prize", rarity = "top",    weight = 1 },
})
local forced = api.draw("gina", "pitypool", common_pick)
check("90th draw forces top rarity", forced.pity_forced == true and forced.rarity == "top")
check("top output redeems counter", forced.cumulative_count == 0, tostring(forced.cumulative_count))

-- ---- Summary -------------------------------------------------------------

print(("\n%d passed, %d failed"):format(passed, failed))
os.exit(failed == 0 and 0 or 1)
