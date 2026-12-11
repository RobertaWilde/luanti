local script_path = arg[0] or ""
local root = script_path:match("^(.*)/tests/[^/]+$") or "mods/trade_escrow"
package.path = root .. "/?.lua;" .. root .. "/core/?.lua;" .. package.path

local FakeWorld = dofile(root .. "/tests/fake_world.lua")
local Codec = dofile(root .. "/core/codec.lua")
local Engine = dofile(root .. "/core/engine.lua")

local trade_count = tonumber(arg[1]) or 1000
local guard_calls = 100000

local function stack(name, index)
	return { name = name .. "_" .. tostring(index), count = 1, wear = 0, meta = {} }
end

local players = { alice = { main = {}, mailbox = {} }, bob = { main = {}, mailbox = {} } }
local events = {}
local storage = FakeWorld.MemoryStorage.new(events)
local inventory = FakeWorld.FakeInventory.new(players, events)
local clock_value = 1700000000
local engine = Engine.new({
	codec = Codec,
	storage = storage,
	inventory = inventory,
	now = function()
		return clock_value
	end,
	ttl = 3600,
	id_prefix = "bench",
})

local order = {}
for index = 1, trade_count do
	order[index] = index
	players.alice.main[index] = stack("alice_item", index)
	players.bob.main[index] = stack("bob_item", index)
	local trade_id = string.format("bench-%05d", index)
	assert(engine:open_trade("alice", "bob", { id = trade_id, ttl = 3600 }).ok)
	assert(engine:offer(trade_id, "alice", "main", index, 1).ok)
	assert(engine:offer(trade_id, "bob", "main", index, 1).ok)
end

for index = trade_count, 2, -1 do
	local swap = (index * 1103515245 + 12345) % (index + 1)
	if swap >= 1 and swap <= index then
		order[index], order[swap] = order[swap], order[index]
	end
end

local guard_start = os.clock()
for call_index = 1, guard_calls do
	local slot_index = (call_index % trade_count) + 1
	engine:allow_inventory_action("alice", "move", {
		from_list = "main",
		from_index = slot_index,
		to_list = "main",
		to_index = ((slot_index * 7) % trade_count) + 1,
		count = 1,
	})
end
local guard_cpu = os.clock() - guard_start

local start_cpu = os.clock()
for _, index in ipairs(order) do
	local confirmation = engine:confirm(string.format("bench-%05d", index), "alice")
	assert(confirmation and confirmation.status == "waiting_other")
end
for _, index in ipairs(order) do
	local confirmation = engine:confirm(string.format("bench-%05d", index), "bob")
	assert(confirmation and confirmation.status == "committed", "commit trade " .. index)
end
local total_cpu = os.clock() - start_cpu

local totals = FakeWorld.count_items(players)
for index = 1, trade_count do
	assert(totals["alice_item_" .. index] == 1, "alice item conservation " .. index)
	assert(totals["bob_item_" .. index] == 1, "bob item conservation " .. index)
end
assert(engine.stats.committed == trade_count, "committed count")
assert(#storage:keys("trade:") == 0, "journal count")
assert(engine:locked_slot_count() == 0, "lock count")

print(string.format("BENCHMARK trades=%d", trade_count))
print(string.format("BENCHMARK commit_cpu_ms=%.3f", total_cpu * 1000))
print(string.format("BENCHMARK us_per_trade=%.3f", total_cpu * 1000000 / trade_count))
print(string.format("BENCHMARK guard_calls=%d guard_ns_per_call=%.3f",
	guard_calls, guard_cpu * 1000000000 / guard_calls))
print(string.format("BENCHMARK storage_flushes=%d player_flush_calls=%d",
	storage.flushes,
	(engine.inventory.flush_counts.alice or 0) + (engine.inventory.flush_counts.bob or 0)))
print("BENCHMARK result=ok")
