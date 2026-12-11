local script_path = arg[0] or ""
local root = script_path:match("^(.*)/tests/[^/]+$") or "mods/trade_escrow"
package.path = root .. "/?.lua;" .. root .. "/core/?.lua;" .. package.path

local Test = dofile(root .. "/tests/test_util.lua")
local FakeWorld = dofile(root .. "/tests/fake_world.lua")
local Codec = dofile(root .. "/core/codec.lua")
local Engine = dofile(root .. "/core/engine.lua")

local TOKEN_META_KEY = FakeWorld.TOKEN_META_KEY

local function stack(name, count, meta, wear)
	return { name = name, count = count or 1, wear = wear or 0, meta = meta or {} }
end

local function new_world(options)
	options = options or {}
	local events = {}
	local players = options.players or {
		alice = {
			main = {
				[1] = stack("default:wood", 10, { description = "Alice wood" }),
				[2] = stack("default:dirt", 32),
			},
			mailbox = {},
		},
		bob = {
			main = {
				[1] = stack("default:stone", 8, { description = "Bob stone" }),
				[2] = stack("default:dirt", 32),
			},
			mailbox = {},
		},
	}
	local storage = FakeWorld.MemoryStorage.new(events)
	local inventory = FakeWorld.FakeInventory.new(players, events)
	inventory.mailbox_enabled = options.mailbox == true
	local clock = options.clock or { value = 1000 }
	local engine = Engine.new({
		codec = Codec,
		storage = storage,
		inventory = inventory,
		now = function()
			return clock.value
		end,
		ttl = options.ttl or 300,
		id_prefix = options.prefix or "harness",
		faults = options.faults,
	})
	return {
		events = events,
		players = players,
		storage = storage,
		inventory = inventory,
		clock = clock,
		engine = engine,
	}
end

local function new_recovery_engine(world)
	return Engine.new({
		codec = Codec,
		storage = world.storage,
		inventory = world.inventory,
		now = function()
			return world.clock.value
		end,
		ttl = 300,
		id_prefix = "recovery",
	})
end

local function clear_events(world)
	for index = #world.events, 1, -1 do
		world.events[index] = nil
	end
end

local function totals(world)
	return FakeWorld.count_items(world.players)
end

local function find_named(world, player_name, item_name)
	local player = world.players[player_name]
	for _, list in pairs(player) do
		if type(list) == "table" then
			for _, item in pairs(list) do
				if type(item) == "table" and item.name == item_name then
					return item
				end
			end
		end
	end
	return nil
end

local function count_named_stacks(world, player_name, item_name)
	local count = 0
	local player = world.players[player_name]
	for _, list in pairs(player) do
		if type(list) == "table" then
			for _, item in pairs(list) do
				if type(item) == "table" and item.name == item_name then
					count = count + 1
				end
			end
		end
	end
	return count
end

local function token_count(world, token)
	local count = 0
	for _, player in pairs(world.players) do
		for _, list in pairs(player) do
			if type(list) == "table" then
				for _, item in pairs(list) do
					if type(item) == "table" and type(item.meta) == "table"
						and item.meta[TOKEN_META_KEY] == token then
						count = count + 1
					end
				end
			end
		end
	end
	return count
end

local function expect_crash(callback, fragment)
	local ok, error_message = pcall(callback)
	Test.ok(not ok and string.find(tostring(error_message), fragment, 1, true) ~= nil,
		"crash boundary raised " .. fragment)
end

Test.group("basic conservation")
do
	local world = new_world()
	local engine = world.engine
	local before = totals(world)

	local opened = engine:open_trade("alice", "bob", { id = "basic-1" })
	Test.ok(opened and opened.ok, "trade opened")

	local offer_alice = engine:offer("basic-1", "alice", "main", 1, 4)
	Test.ok(offer_alice and offer_alice.ok, "offer accepted")

	local offer_bob = engine:offer("basic-1", "bob", "main", 1, 5)
	Test.ok(offer_bob and offer_bob.ok, "second offer accepted")

	Test.ok(world.players.alice.main[1].count == 10, "offered item remains in source during open trade")
	Test.ok(engine:is_locked("alice", "main", 1) == "basic-1", "source stack is lock-tagged")

	local first_confirm = engine:confirm("basic-1", "alice")
	Test.ok(first_confirm and first_confirm.status == "waiting_other", "first confirmation waits")

	clear_events(world)
	local second_confirm = engine:confirm("basic-1", "bob")
	Test.ok(second_confirm and second_confirm.ok and second_confirm.status == "committed",
		"second confirmation completes")

	Test.ok(world.players.alice.main[1].count == 6, "alice keeps remainder")
	Test.ok(world.players.bob.main[1].count == 3, "bob keeps stone remainder")

	local alice_stone = find_named(world, "alice", "default:stone")
	local bob_wood = find_named(world, "bob", "default:wood")
	Test.ok(alice_stone and alice_stone.count == 5, "alice receives stone")
	Test.ok(bob_wood and bob_wood.count == 4, "bob receives wood")
	Test.eq(totals(world), before, "quantity conserved")
	Test.eq(world.storage:keys("trade:"), {}, "journal removed after commit")
	Test.ok((world.inventory.flush_counts.alice or 0) >= 2
		and (world.inventory.flush_counts.bob or 0) >= 2, "both players were flushed")

	local first_storage_event
	local first_set_event
	for index, event in ipairs(world.events) do
		if event.type == "storage_flush" and not first_storage_event then
			first_storage_event = index
		elseif event.type == "inventory_set" and not first_set_event then
			first_set_event = index
		end
	end
	Test.ok(first_storage_event and first_set_event and first_storage_event < first_set_event,
		"journal was flushed before inventory mutation")

	local repeated = engine:confirm("basic-1", "alice")
	Test.ok(repeated and repeated.repeated == true, "no duplicate delivery on repeated confirm")
	Test.eq(totals(world), before, "quantity conserved after repeated confirm")
	Test.ok(engine:locked_slot_count() == 0, "slot lock index cleared after commit")
	Test.ok(token_count(world, "basic-1:delivery:A") == 0
		and token_count(world, "basic-1:delivery:B") == 0, "recovery markers are cleaned on success")
end

Test.group("cancel and disconnect")
do
	local world = new_world()
	local engine = world.engine
	local before = totals(world)

	engine:open_trade("alice", "bob", { id = "disconnect-1" })
	engine:offer("disconnect-1", "alice", "main", 1, 4)
	engine:offer("disconnect-1", "bob", "main", 1, 5)

	local canceled = engine:on_disconnect("alice")
	Test.ok(canceled == 1, "disconnect is handled")
	Test.ok(world.players.alice.main[1].count == 10, "source count restored")
	Test.ok(engine:is_locked("alice", "main", 1) == nil, "lock removed")
	Test.ok(world.players.alice.main[1].meta.description == "Alice wood", "custom metadata restored")
	Test.eq(totals(world), before, "disconnect conserves items")
	Test.ok(engine:status("disconnect-1").status == "canceled", "no active trade after disconnect")
	Test.eq(world.storage:keys("trade:"), {}, "disconnect journal removed")

	local reopened = engine:open_trade("alice", "bob", { id = "disconnect-2" })
	Test.ok(reopened and reopened.ok, "player can start another trade after reconnect cleanup")
	local forbidden_cancel, forbidden_error = engine:cancel("disconnect-2", "player_command", "mallory")
	Test.ok(forbidden_cancel == nil and forbidden_error == "player is not part of this trade",
		"non-participant cannot cancel trade")
	Test.ok(engine:status("disconnect-2", "mallory") == nil, "non-participant cannot read trade status")
	local cleanup_cancel = engine:cancel("disconnect-2", "test cleanup")
	Test.ok(cleanup_cancel and cleanup_cancel.ok, "system cleanup cancels trade")
end

Test.group("deadline sweep")
do
	local world = new_world({ ttl = 10 })
	local engine = world.engine
	world.clock.value = 5000
	engine:open_trade("timeout-1", "alice", "bob", { id = "timeout-1" })
	engine:offer("timeout-1", "alice", "main", 1, 4)
	engine:offer("timeout-1", "bob", "main", 1, 5)

	world.clock.value = 5011
	local expired = engine:sweep()
	Test.ok(expired == 1, "deadline fires")
	Test.ok(world.players.alice.main[1].count == 10, "locked item restored")
	Test.ok(engine.trades["timeout-1"] == nil, "no hanging active trade")
	Test.eq(world.storage:keys("trade:"), {}, "timeout journal removed")
end

Test.group("crash before commit")
do
	local world = new_world()
	local engine = world.engine
	local before = totals(world)
	engine:open_trade("alice", "bob", { id = "crash-open" })
	engine:offer("crash-open", "alice", "main", 1, 4)
	engine:offer("crash-open", "bob", "main", 1, 5)

	local recovered_engine = new_recovery_engine(world)
	local recovery = recovered_engine:recover()
	Test.ok(recovery.canceled == 1 and recovery.committed == 0 and #recovery.errors == 0,
		"open trade becomes recovery cleanup")
	Test.ok(recovered_engine:locked_slot_count() == 0, "recovery rebuilds and releases locks")
	Test.eq(totals(world), before, "recovery conserves items")
	Test.eq(world.storage:keys("trade:"), {}, "recovery removes open journal")

	local second_recovery = recovered_engine:recover()
	Test.ok(second_recovery.loaded == 0 and #second_recovery.errors == 0, "idempotent second recovery")
end

Test.group("crash after commit intent")
do
	local world = new_world({
		faults = {
			after_commit_journal = function()
				error("simulated journal crash")
			end,
		},
	})
	local engine = world.engine
	local before = totals(world)
	engine:open_trade("alice", "bob", { id = "crash-commit" })
	engine:offer("crash-commit", "alice", "main", 1, 4)
	engine:offer("crash-commit", "bob", "main", 1, 5)
	engine:confirm("crash-commit", "alice")
	expect_crash(function()
		return engine:confirm("crash-commit", "bob")
	end, "simulated journal crash")
	Test.ok(world.storage:get("trade:crash-commit") ~= nil, "commit journal survived")

	local recovered_engine = new_recovery_engine(world)
	local recovery = recovered_engine:recover()
	Test.ok(recovery.committed == 1 and #recovery.errors == 0, "recovered commit completes")
	Test.eq(totals(world), before, "recovered commit conserves items")
	local alice_stone = find_named(world, "alice", "default:stone")
	Test.ok(alice_stone and alice_stone.count == 5, "recovered delivery exists")
	Test.eq(world.storage:keys("trade:"), {}, "recovered commit removes journal")
end

Test.group("crash mid deduction and mid delivery")
do
	local deduction_world = new_world({
		faults = {
			after_deduct_A_mutation = function()
				error("simulated deduction crash")
			end,
		},
	})
	local deduction_engine = deduction_world.engine
	local before_deduction = totals(deduction_world)
	deduction_engine:open_trade("alice", "bob", { id = "crash-deduct" })
	deduction_engine:offer("crash-deduct", "alice", "main", 1, 4)
	deduction_engine:offer("crash-deduct", "bob", "main", 1, 5)
	deduction_engine:confirm("crash-deduct", "alice")
	expect_crash(function()
		return deduction_engine:confirm("crash-deduct", "bob")
	end, "simulated deduction crash")
	Test.ok(deduction_world.players.alice.main[1].count == 6, "alice was already deducted")

	local deduction_recovery = new_recovery_engine(deduction_world):recover()
	Test.ok(deduction_recovery.committed == 1 and #deduction_recovery.errors == 0,
		"mid-commit deduction recovery completes")
	Test.ok(deduction_world.players.alice.main[1].count == 6, "mid-commit recovery keeps deduction")
	Test.eq(totals(deduction_world), before_deduction, "mid-commit recovery conserves")
	Test.ok(find_named(deduction_world, "alice", "default:stone") ~= nil, "stone delivery present")
	Test.ok(find_named(deduction_world, "bob", "default:wood") ~= nil, "wood delivery present")

	local delivery_world = new_world({
		faults = {
			after_deliver_deliver_to_A_mutation = function()
				error("simulated delivery crash")
			end,
		},
	})
	local delivery_engine = delivery_world.engine
	local before_delivery = totals(delivery_world)
	delivery_engine:open_trade("alice", "bob", { id = "crash-delivery" })
	delivery_engine:offer("crash-delivery", "alice", "main", 1, 4)
	delivery_engine:offer("crash-delivery", "bob", "main", 1, 5)
	delivery_engine:confirm("crash-delivery", "alice")
	expect_crash(function()
		return delivery_engine:confirm("crash-delivery", "bob")
	end, "simulated delivery crash")

	local delivery_recovery = new_recovery_engine(delivery_world):recover()
	Test.ok(delivery_recovery.committed == 1 and #delivery_recovery.errors == 0,
		"mid-commit delivery recovery completes")
	Test.eq(totals(delivery_world), before_delivery, "mid-commit delivery recovery conserves")
	Test.ok(count_named_stacks(delivery_world, "alice", "default:stone") == 1, "no duplicate stone delivery")
	Test.ok(count_named_stacks(delivery_world, "bob", "default:wood") == 1, "no duplicate wood delivery")
	Test.eq(delivery_world.storage:keys("trade:"), {}, "mid-commit recovery removes journal")
end

Test.group("full inventory mailbox")
do
	local full_main = {
		[1] = stack("default:wood", 99, { description = "stacked wood" }),
		[2] = stack("default:dirt", 99),
		[3] = stack("default:cobble", 99),
		[4] = stack("default:sand", 99),
		[5] = stack("default:gravel", 99),
		[6] = stack("default:clay", 99),
		[7] = stack("default:brick", 99),
		[8] = stack("default:coal", 99),
	}
	local world = new_world({
		mailbox = true,
		players = {
			alice = { main = full_main, mailbox = {} },
			bob = { main = { [1] = stack("default:stone", 5) }, mailbox = {} },
		},
	})
	world.inventory.list_sizes.main = 8
	local engine = world.engine
	local before = totals(world)
	engine:open_trade("alice", "bob", { id = "mailbox-1" })
	engine:offer("mailbox-1", "alice", "main", 1, 1)
	engine:offer("mailbox-1", "bob", "main", 1, 5)
	local committed = engine:confirm("mailbox-1", "alice")
	Test.ok(committed and committed.status == "waiting_other", "first confirmation waits")
	committed = engine:confirm("mailbox-1", "bob")
	Test.ok(committed and committed.ok, "trade completes into mailbox")
	Test.ok(world.players.alice.mailbox[1]
		and world.players.alice.mailbox[1].name == "default:stone"
		and world.players.alice.mailbox[1].count == 5, "mailbox has delivered stack")
	Test.ok(world.players.alice.main[1].count == 98, "main inventory kept its remainder")
	Test.eq(totals(world), before, "mailbox path conserves")
	Test.eq(world.storage:keys("trade:"), {}, "mailbox trade removes journal")
end

Test.group("player flush failure recovery")
do
	local world = new_world()
	local engine = world.engine
	local before = totals(world)
	world.inventory.fail_flush.alice = 1
	engine:open_trade("alice", "bob", { id = "flush-fail" })
	engine:offer("flush-fail", "alice", "main", 1, 4)
	engine:offer("flush-fail", "bob", "main", 1, 5)
	engine:confirm("flush-fail", "alice")
	local result, error_message = engine:confirm("flush-fail", "bob")
	Test.ok((result == nil or result == false)
		and string.find(tostring(error_message), "flush", 1, true) ~= nil,
		"failed player flush keeps journal")
	Test.ok(world.storage:get("trade:flush-fail") ~= nil, "mutations and journal coexist")

	local recovery = new_recovery_engine(world):recover()
	Test.ok(recovery.committed == 1 and #recovery.errors == 0, "recovery finalizes after flush retry")
	Test.eq(totals(world), before, "flush failure does not duplicate")
	Test.eq(world.storage:keys("trade:"), {}, "retry removes journal")
end

Test.group("1000 interleaved trades")
do
	local players = { alice = { main = {}, mailbox = {} }, bob = { main = {}, mailbox = {} } }
	local world = new_world({ players = players, prefix = "stress" })
	local engine = world.engine
	local count = 1000
	local ids = {}
	for index = 1, count do
		local trade_id = string.format("stress-%04d", index)
		ids[index] = trade_id
		players.alice.main[index] = stack("alice_item_" .. index, 1, { trade_index = tostring(index) })
		players.bob.main[index] = stack("bob_item_" .. index, 1, { trade_index = tostring(index) })
		local opened = engine:open_trade("alice", "bob", { id = trade_id, ttl = 3600 })
		assert(opened and opened.ok, "open " .. trade_id)
		local offer_alice = engine:offer(trade_id, "alice", "main", index, 1)
		assert(offer_alice and offer_alice.ok, "offer alice " .. trade_id)
		local offer_bob = engine:offer(trade_id, "bob", "main", index, 1)
		assert(offer_bob and offer_bob.ok, "offer bob " .. trade_id)
	end

	local order = {}
	for index = 1, count do
		order[index] = index
	end
	for index = count, 2, -1 do
		local swap = (math.random(index) % index) + 1
		order[index], order[swap] = order[swap], order[index]
	end

	for _, index in ipairs(order) do
		local confirmation = engine:confirm(ids[index], "alice")
		assert(confirmation and confirmation.status == "waiting_other", "alice confirm " .. ids[index])
	end
	for _, index in ipairs(order) do
		local confirmation = engine:confirm(ids[index], "bob")
		assert(confirmation and confirmation.status == "committed", "bob confirm " .. ids[index])
	end

	Test.ok(engine.stats.committed == count, "1000 trades complete")
	Test.eq(world.storage:keys("trade:"), {}, "1000 journals are removed")
	Test.ok(engine:locked_slot_count() == 0, "1000 trades release all locks")

	local conserved = totals(world)
	local exactly_once = true
	for index = 1, count do
		if conserved["alice_item_" .. index] ~= 1 or conserved["bob_item_" .. index] ~= 1 then
			exactly_once = false
		end
		local alice_source = players.alice.main[index]
		local bob_source = players.bob.main[index]
		if type(alice_source) == "table" and alice_source.name == "alice_item_" .. index then
			exactly_once = false
		end
		if type(bob_source) == "table" and bob_source.name == "bob_item_" .. index then
			exactly_once = false
		end
	end
	Test.ok(exactly_once, "1000 trades do not duplicate items or leave source stacks")
	Test.ok(engine.stats.cancelled == 0, "no interleaved trade was cancelled")
end

Test.group("virtual one-day soak")
do
	local players = { alice = { main = {}, mailbox = {} }, bob = { main = {}, mailbox = {} } }
	local world = new_world({ players = players, ttl = 60, prefix = "soak" })
	local engine = world.engine
	local count = 50
	for index = 1, count do
		players.alice.main[index] = stack("soak_alice_" .. index, 1)
		players.bob.main[index] = stack("soak_bob_" .. index, 1)
		local trade_id = "soak-" .. index
		engine:open_trade("alice", "bob", { id = trade_id, ttl = 60 })
		engine:offer(trade_id, "alice", "main", index, 1)
		engine:offer(trade_id, "bob", "main", index, 1)
	end

	local expired_total = 0
	for hour = 1, 24 do
		world.clock.value = hour * 3600
		expired_total = expired_total + engine:sweep()
	end
	Test.ok(expired_total == count, "one-day sweep expires every trade")
	Test.ok(engine.stats.cancelled == count, "one-day soak has no active trade")
	Test.eq(world.storage:keys("trade:"), {}, "one-day soak has no journal")
	Test.ok(engine:locked_slot_count() == 0, "one-day soak releases every lock")
end

local success = Test.summary()
os.exit(success and 0 or 1)
