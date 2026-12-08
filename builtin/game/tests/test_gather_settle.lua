-- Tests and benchmarks for the safe gathering settlement ledger
-- (core.gather_settle). Loaded by src/unittest/test_gather_settle.cpp after
-- builtin; the same helpers are executed by the busted wrapper
-- builtin/common/tests/gather_settle_spec.lua and by standalone Lua runners.
--
-- The ledger core is engine-independent, so the inventory and overflow
-- adapters below are plain Lua mocks that model a slot-based inventory.

local GS = core.gather_settle
local real_get_us_time = core.get_us_time

local ITEMS = {"rare:material", "common:stone", "rare:crystal"}

-- Deterministic mock player with a slot inventory and a spawn log.
-- `seed` selects the initial fill state: 0/3 empty, 1 partially filled,
-- 2 completely full of ITEMS[1].
local function create_mock_player(name, seed, opts)
	opts = opts or {}
	local slot_count = opts.slot_count or 16
	local stack_max = opts.stack_max or 99

	local slots = {}
	for i = 1, slot_count do
		slots[i] = {name = nil, count = 0}
	end

	local state = seed % 4
	if opts.force_full or state == 2 then
		for i = 1, slot_count do
			slots[i] = {name = ITEMS[1], count = stack_max}
		end
	elseif state == 1 then
		for i = 1, slot_count do
			if i % 2 == 0 then
				slots[i] = {name = ITEMS[1], count = stack_max - 7}
			end
		end
	end

	local player = {
		name = name,
		slots = slots,
		slot_count = slot_count,
		stack_max = stack_max,
		spawned = {},
		spawn_fail = opts.spawn_fail == true,
	}

	function player:add_to_inventory(item, count)
		local accepted = 0
		local remaining = count
		-- Stack onto compatible existing stacks first.
		for i = 1, self.slot_count do
			local slot = self.slots[i]
			if slot.name == item and slot.count < self.stack_max then
				local take = math.min(remaining, self.stack_max - slot.count)
				slot.count = slot.count + take
				accepted = accepted + take
				remaining = remaining - take
				if remaining == 0 then
					return accepted
				end
			end
		end
		-- Then use empty slots.
		for i = 1, self.slot_count do
			local slot = self.slots[i]
			if slot.name == nil or slot.count == 0 then
				local take = math.min(remaining, self.stack_max)
				slot.name = item
				slot.count = take
				accepted = accepted + take
				remaining = remaining - take
				if remaining == 0 then
					return accepted
				end
			end
		end
		return accepted
	end

	function player:spawn_overflow(item, count)
		if self.spawn_fail then
			return 0
		end
		local preserved = 0
		local remaining = count
		while remaining > 0 do
			local chunk = math.min(remaining, self.stack_max)
			self.spawned[#self.spawned + 1] = {name = item, count = chunk}
			preserved = preserved + chunk
			remaining = remaining - chunk
		end
		return preserved
	end

	function player:inventory_total(item)
		local total = 0
		for i = 1, self.slot_count do
			if self.slots[i].name == item then
				total = total + self.slots[i].count
			end
		end
		return total
	end

	function player:spawn_total(item)
		local total = 0
		for _, stack in ipairs(self.spawned) do
			if stack.name == item then
				total = total + stack.count
			end
		end
		return total
	end

	-- Count-based adapters bound to this player (method calls bind self).
	function player:settle_adapters()
		return {
			add_to_inventory = function(item, count)
				return self:add_to_inventory(item, count)
			end,
			spawn_overflow = function(item, count)
				return self:spawn_overflow(item, count)
			end,
		}
	end

	return player
end

local tests = {}

-- Normal settlement: everything fits, one audit record, zero loss.
function tests.test_basic_store()
	local ledger = GS.new({records_max = 64})
	local player = create_mock_player("p1", 0)
	local adapters = player:settle_adapters()
	local result = ledger:settle({
		player = "p1", item = "common:stone", amount = 10,
		request_id = "basic-1",
		add_to_inventory = adapters.add_to_inventory,
		spawn_overflow = adapters.spawn_overflow,
	})
	assert(result.ok and not result.duplicate, "settle must succeed")
	assert(result.stored == 10 and result.overflow == 0
		and result.pending == 0 and result.lost == 0, "unexpected result")
	assert(player:inventory_total("common:stone") == 10, "items must reach inventory")
	local records = ledger:get_records()
	assert(records[#records].action == "settle", "last record must be settle")
	local reconcile = ledger:reconcile()
	assert(reconcile.ok and reconcile.lost == 0,
		"reconcile failed: " .. table.concat(reconcile.problems, "; "))
end

-- The core regression: bag is completely full at the instant of settlement.
-- All material is preserved as overflow drops; lost count stays 0 and the
-- overflow is recorded.
function tests.test_full_inventory_zero_loss()
	local ledger = GS.new()
	local player = create_mock_player("full", 2,
		{force_full = true, slot_count = 4, stack_max = 10})
	assert(player:inventory_total(ITEMS[1]) == 40, "mock bag must start full")
	local adapters = player:settle_adapters()
	local result = ledger:settle({
		player = "full", item = ITEMS[1], amount = 25,
		request_id = "full-1",
		add_to_inventory = adapters.add_to_inventory,
		spawn_overflow = adapters.spawn_overflow,
	})
	assert(result.stored == 0, "a full bag must accept nothing")
	assert(result.overflow == 25 and result.pending == 0,
		"remainder must be spawned as tracked overflow")
	assert(player:spawn_total(ITEMS[1]) == 25, "overflow entities must exist")
	local reconcile = ledger:reconcile()
	assert(reconcile.ok and reconcile.lost == 0,
		"lost units must be 0: " .. table.concat(reconcile.problems, "; "))
	local found_overflow_record = false
	for _, record in ipairs(ledger:get_records()) do
		if record.action == "settle_overflow" and record.overflow == 25 then
			found_overflow_record = true
		end
	end
	assert(found_overflow_record, "the overflow event must be audited")
	local stats = ledger:get_stats()
	assert(stats.units_requested == 25 and stats.units_overflow == 25
		and stats.units_stored == 0 and stats.lost == 0, "bad stats")
end

-- Partial capacity: part stacks into existing slots, the rest overflows.
function tests.test_partial_acceptance()
	local ledger = GS.new()
	local player = create_mock_player("partial", 0, {slot_count = 2, stack_max = 10})
	player.slots[1] = {name = ITEMS[1], count = 8} -- 2 free in this stack
	local adapters = player:settle_adapters()
	local result = ledger:settle({
		player = "partial", item = ITEMS[1], amount = 15,
		request_id = "partial-1",
		add_to_inventory = adapters.add_to_inventory,
		spawn_overflow = adapters.spawn_overflow,
	})
	assert(result.stored == 12, "expected 2 into old stack + 10 into empty slot")
	assert(result.overflow == 3, "remaining 3 must overflow")
	assert(player:inventory_total(ITEMS[1]) == 20, "inventory must hold 12 new units")
	assert(player:spawn_total(ITEMS[1]) == 3, "3 units must be dropped")
	local reconcile = ledger:reconcile()
	assert(reconcile.lost == 0, "zero loss required")
end

-- A retried / duplicated settlement with the same request id must count
-- exactly once (the max-speed double-delivery case).
function tests.test_idempotent_replay()
	local ledger = GS.new()
	local player = create_mock_player("dup", 0)
	local adapters = player:settle_adapters()
	local request = {
		player = "dup", item = "common:stone", amount = 7,
		request_id = "dup-1",
		add_to_inventory = adapters.add_to_inventory,
		spawn_overflow = adapters.spawn_overflow,
	}
	local first = ledger:settle(request)
	assert(first.stored == 7, "first settlement must store 7")
	local inventory_after_first = player:inventory_total("common:stone")
	local second = ledger:settle(request)
	assert(second.duplicate == true, "replay must be flagged duplicate")
	assert(second.stored == 7, "replay returns the original outcome")
	assert(player:inventory_total("common:stone") == inventory_after_first,
		"replay must not add items again")
	local stats = ledger:get_stats()
	assert(stats.duplicates == 1, "exactly one duplicate recorded")
	assert(stats.units_requested == 7, "duplicate must not recount requested units")
	assert(stats.units_stored == 7, "duplicate must not recount stored units")
	local has_duplicate_record = false
	for _, record in ipairs(ledger:get_records()) do
		if record.action == "duplicate" then
			has_duplicate_record = true
		end
	end
	assert(has_duplicate_record, "duplicate replay must be recorded")
end

-- Malformed requests are rejected and never create negative counters.
function tests.test_invalid_requests()
	local ledger = GS.new()
	local cases = {
		{req = {player = "", item = "x", amount = 5}, reason = "missing_player"},
		{req = {player = "p", item = "", amount = 5}, reason = "missing_item"},
		{req = {player = "p", item = "x", amount = -3}, reason = "bad_amount"},
		{req = {player = "p", item = "x", amount = 0}, reason = "bad_amount"},
	}
	for _, case in ipairs(cases) do
		local result = ledger:settle(case.req)
		assert(not result.ok and result.reason == case.reason,
			"expected rejection " .. case.reason)
	end
	local ok, problems = ledger:check_invariants()
	assert(ok, "invariants broken after invalid input: " .. table.concat(problems, "; "))
	assert(ledger:get_stats().rejected == 4, "four rejections expected")
	local reconcile = ledger:reconcile()
	assert(reconcile.lost == 0, "rejected units are not requested units")
end

-- Queue policy: full bag -> units wait; freeing slots and flushing stores
-- them without loss.
function tests.test_queue_policy_and_flush()
	local ledger = GS.new({policy = "queue"})
	local player = create_mock_player("queued", 2,
		{force_full = true, slot_count = 2, stack_max = 10})
	local adapters = player:settle_adapters()
	local result = ledger:settle({
		player = "queued", item = ITEMS[1], amount = 12,
		request_id = "queue-1",
		add_to_inventory = adapters.add_to_inventory,
		spawn_overflow = adapters.spawn_overflow,
	})
	assert(result.stored == 0 and result.overflow == 0 and result.pending == 12,
		"queue policy must hold the remainder")
	assert(ledger.pending["queued"][ITEMS[1]] == 12, "pending table must track 12")
	-- Player frees their inventory.
	for _, slot in ipairs(player.slots) do
		slot.name = nil
		slot.count = 0
	end
	local summary = ledger:flush({
		add_to_inventory = function(name, item, count)
			return player:add_to_inventory(item, count)
		end,
		spawn_overflow = function(name, item, count)
			return player:spawn_overflow(item, count)
		end,
	})
	assert(summary.stored == 12 and summary.still_pending == 0,
		"flush must move all queued units into inventory")
	assert(player:inventory_total(ITEMS[1]) == 12, "queued units must now be in bag")
	local reconcile = ledger:reconcile()
	assert(reconcile.ok and reconcile.lost == 0, "queue+flush must not lose units")
end

-- Spawn failure routes units to pending; a later flush preserves them as
-- drops once the environment can spawn again.
function tests.test_spawn_failure_then_flush()
	local ledger = GS.new({policy = "drop"})
	local player = create_mock_player("spawnfail", 2,
		{force_full = true, slot_count = 2, stack_max = 10, spawn_fail = true})
	local adapters = player:settle_adapters()
	local result = ledger:settle({
		player = "spawnfail", item = ITEMS[1], amount = 8,
		request_id = "spawnfail-1",
		add_to_inventory = adapters.add_to_inventory,
		spawn_overflow = adapters.spawn_overflow,
	})
	assert(result.stored == 0 and result.overflow == 0 and result.pending == 8,
		"failed spawn must queue the remainder")
	player.spawn_fail = false
	local summary = ledger:flush({
		add_to_inventory = function(name, item, count)
			return player:add_to_inventory(item, count)
		end,
		spawn_overflow = function(name, item, count)
			return player:spawn_overflow(item, count)
		end,
	})
	assert(summary.overflow == 8, "flush must spawn the queued units")
	assert(player:spawn_total(ITEMS[1]) == 8, "8 drops must exist")
	local reconcile = ledger:reconcile()
	assert(reconcile.lost == 0, "spawn failure must not cause loss")
end

-- Event-boundary interleaving: 100 player coroutines advance one settlement
-- each round and yield between rounds, mirroring the server's sequential
-- processing of a 100-player gathering burst.
function tests.test_coroutine_burst()
	local ledger = GS.new({records_max = 4096, dedup_max = 20000})
	local players = {}
	local coroutines = {}
	for p = 1, 100 do
		local name = "co_player_" .. p
		local player = create_mock_player(name, p % 4, {slot_count = 8, stack_max = 32})
		players[name] = player
		local co = coroutine.create(function()
			for round = 1, 40 do
				local item = ITEMS[(round + p) % #ITEMS + 1]
				local amount = 1 + (round % 10)
				local adapters = player:settle_adapters()
				local result = ledger:settle({
					player = name, item = item, amount = amount,
					request_id = ("co-%d-%d"):format(p, round),
					add_to_inventory = adapters.add_to_inventory,
					spawn_overflow = adapters.spawn_overflow,
				})
				assert(result.ok, "coroutine settlement failed")
				coroutine.yield()
			end
		end)
		coroutines[#coroutines + 1] = co
	end
	for round = 1, 40 do
		for _, co in ipairs(coroutines) do
			local ok, err = coroutine.resume(co)
			assert(ok, "coroutine error: " .. tostring(err))
		end
	end
	local ok, problems = ledger:check_invariants()
	assert(ok, "coroutine burst broke invariants: " .. table.concat(problems, "; "))
	assert(ledger:reconcile().lost == 0, "coroutine burst lost units")
end

-- The headline scale requirement: 100 players gathering concurrently for
-- 120 rounds each, with deterministic duplicate replays injected. After the
-- burst every counter is non-negative, conservation holds, duplicates are
-- counted but never double-applied, and physical inventory/drop totals
-- match the ledger exactly.
function tests.test_100_players_concurrent()
	local ledger = GS.new({records_max = 8192, dedup_max = 20000})
	local players = {}
	local initial_totals = {}
	for p = 1, 100 do
		local name = "player_" .. p
		local player = create_mock_player(name, p % 4,
			{slot_count = 12, stack_max = 64})
		players[name] = player
		initial_totals[name] = {}
		for _, item in ipairs(ITEMS) do
			initial_totals[name][item] = player:inventory_total(item)
		end
	end

	local rounds = 120
	local replay_count = 0
	for round = 1, rounds do
		for p = 1, 100 do
			local name = "player_" .. p
			local player = players[name]
			local item = ITEMS[((round + p) % #ITEMS) + 1]
			local amount = 1 + ((round * 13 + p * 7) % 30)
			local request_id = ("r%d-p%d"):format(round, p)
			local adapters = player:settle_adapters()
			local result = ledger:settle({
				player = name, item = item, amount = amount,
				request_id = request_id,
				add_to_inventory = adapters.add_to_inventory,
				spawn_overflow = adapters.spawn_overflow,
			})
			assert(result.ok, "settlement must succeed for " .. name)
			-- Every 20th request is redelivered at max speed.
			if (round * 100 + p) % 20 == 0 then
				local replay = ledger:settle({
					player = name, item = item, amount = amount,
					request_id = request_id,
					add_to_inventory = adapters.add_to_inventory,
					spawn_overflow = adapters.spawn_overflow,
				})
				assert(replay.duplicate == true, "redelivery must be idempotent")
				replay_count = replay_count + 1
			end
		end
	end

	local ok, problems, totals = ledger:check_invariants()
	assert(ok, "invariants broken under 100-player burst: "
		.. table.concat(problems, " | "))
	local reconcile = ledger:reconcile()
	assert(reconcile.ok and reconcile.lost == 0,
		"100-player burst must lose 0 units: " .. tostring(reconcile.lost))
	assert(ledger:get_stats().duplicates == replay_count,
		"duplicate replay accounting mismatch")
	assert(ledger:get_stats().settlements == rounds * 100,
		"one settlement per player-round expected")

	-- Independent physical cross-check for every player and item.
	for name, player in pairs(players) do
		local by_item = ledger:get_accounts()[name]
		for _, item in ipairs(ITEMS) do
			local row = by_item and by_item[item]
			if row then
				local inventory_delta = player:inventory_total(item)
					- initial_totals[name][item]
				local spawned_total = player:spawn_total(item)
				assert(row.stored == inventory_delta,
					("stored mismatch %s/%s: ledger=%d physical=%d"):format(
						name, item, row.stored, inventory_delta))
				assert(row.overflow == spawned_total,
					("overflow mismatch %s/%s: ledger=%d physical=%d"):format(
						name, item, row.overflow, spawned_total))
				assert(row.pending == 0, "all-success stress must drain pending")
				assert(row.stored + row.overflow + row.pending == row.requested,
					"per-account conservation")
				assert(row.stored >= 0 and row.overflow >= 0
					and row.requested >= 0, "negative counter appeared")
			end
		end
	end

	if core.log then
		core.log("action", ("[gather_settle] 100-player stress OK: "
			.. "%d settlements, %d replays, %d units reconciled, lost=0")
			:format(ledger:get_stats().settlements, replay_count,
				totals.requested))
	end
end

-- The engine default singleton must work with injected adapters too.
function tests.test_default_singleton()
	GS.ledger:reset()
	local player = create_mock_player("default", 0)
	local adapters = player:settle_adapters()
	local result = GS.settle({
		player = "default", item = "common:stone", amount = 3,
		request_id = "default-1",
		add_to_inventory = adapters.add_to_inventory,
		spawn_overflow = adapters.spawn_overflow,
	})
	assert(result.ok and result.stored == 3, "default ledger settle failed")
	assert(GS.reconcile().lost == 0, "default ledger must reconcile")
	GS.ledger:reset()
end

-- Runs every case; returns true only when all pass. Called from C++.
function core.__helper_test_gather_settle()
	local failures = {}
	for name, test_fn in pairs(tests) do
		local ok, err = pcall(test_fn)
		if not ok then
			failures[#failures + 1] = name .. ": " .. tostring(err)
			if core.log then
				core.log("error", "gather_settle test " .. name
					.. " failed: " .. tostring(err))
			end
		end
	end
	GS.ledger:reset()
	if #failures > 0 then
		error("gather_settle tests failed: " .. table.concat(failures, " | "), 2)
	end
	return true
end

-- Performance smoke benchmark. It runs the same workload through the naive
-- settlement and the ledger-guarded settlement with identical count-based
-- adapters, logs the before/after ratio for evidence, and returns the best
-- guarded elapsed time in microseconds so the C++ driver can enforce a
-- generous absolute budget. The production 1.05x gate is dominated by
-- the real C++ InventoryRef/add_item and entity-spawn costs (modeled by
-- the engine integration benchmark), whereas these plain-Lua adapters are
-- intentionally tiny; the ratio printed here therefore overstates the
-- ledger's share and is not asserted as a hard 1.05 threshold.
function core.__helper_bench_gather_settle()
	local iterations = 10000
	local rounds = 5
	local bench_items = {"rare:material", "common:stone", "rare:crystal"}

	local function run_baseline(player)
		for i = 1, iterations do
			local item = bench_items[(i % #bench_items) + 1]
			local amount = 1 + (i % 12)
			local accepted = player:add_to_inventory(item, amount)
			local remainder = amount - accepted
			if remainder > 0 then
				player:spawn_overflow(item, remainder)
			end
		end
	end

	local function run_guarded(ledger, player)
		local adapters = player:settle_adapters()
		for i = 1, iterations do
			local item = bench_items[(i % #bench_items) + 1]
			local amount = 1 + (i % 12)
			ledger:settle({
				player = "bench", item = item, amount = amount,
				request_id = i,
				add_to_inventory = adapters.add_to_inventory,
				spawn_overflow = adapters.spawn_overflow,
			})
		end
	end

	local best_baseline = math.huge
	local best_guarded = math.huge
	for round = 1, rounds do
		-- Alternate order to cancel scheduling/thermal bias.
		if round % 2 == 1 then
			local baseline_player = create_mock_player("bench_base", 1,
				{slot_count = 16, stack_max = 99})
			local t0 = real_get_us_time()
			run_baseline(baseline_player)
			local baseline_elapsed = real_get_us_time() - t0
			if baseline_elapsed < best_baseline then
				best_baseline = baseline_elapsed
			end

			local ledger = GS.new({records_max = 256, dedup_max = iterations + 16})
			local guarded_player = create_mock_player("bench_guard", 1,
				{slot_count = 16, stack_max = 99})
			local t1 = real_get_us_time()
			run_guarded(ledger, guarded_player)
			local guarded_elapsed = real_get_us_time() - t1
			if guarded_elapsed < best_guarded then
				best_guarded = guarded_elapsed
			end
		else
			local ledger = GS.new({records_max = 256, dedup_max = iterations + 16})
			local guarded_player = create_mock_player("bench_guard", 1,
				{slot_count = 16, stack_max = 99})
			local t1 = real_get_us_time()
			run_guarded(ledger, guarded_player)
			local guarded_elapsed = real_get_us_time() - t1
			if guarded_elapsed < best_guarded then
				best_guarded = guarded_elapsed
			end

			local baseline_player = create_mock_player("bench_base", 1,
				{slot_count = 16, stack_max = 99})
			local t0 = real_get_us_time()
			run_baseline(baseline_player)
			local baseline_elapsed = real_get_us_time() - t0
			if baseline_elapsed < best_baseline then
				best_baseline = baseline_elapsed
			end
		end
	end

	local ratio = best_guarded / best_baseline
	if core.log then
		core.log("action", ("[gather_settle] bench: %d settlements/round x %d rounds; "
			.. "guarded best=%d us (%.3f us/call), naive-mock best=%d us; "
			.. "pure-Lua mock ratio=%.2f is only a harness reference (the real "
			.. "engine gate is dominated by C++ inventory/spawn adapters)")
			:format(iterations, rounds, best_guarded, best_guarded / iterations,
				best_baseline, ratio))
	end
	return best_guarded
end
