local script_path = arg[0] or ""
local root = script_path:match("^(.*)/tests/[^/]+$") or "mods/trade_escrow"
package.path = root .. "/?.lua;" .. root .. "/core/?.lua;" .. package.path

local Test = dofile(root .. "/tests/test_util.lua")

local function copy_table(value)
	if type(value) ~= "table" then
		return value
	end
	local result = {}
	for key, item in pairs(value) do
		result[key] = copy_table(item)
	end
	return result
end

local MockMetaRef = {}
MockMetaRef.__index = MockMetaRef

function MockMetaRef.new(values)
	return setmetatable({ values = values or {} }, MockMetaRef)
end

function MockMetaRef:get_string(key)
	return self.values[key] or ""
end

function MockMetaRef:set_string(key, value)
	self.values[key] = value
end

local MockItemStack = {}
MockItemStack.__index = MockItemStack

function MockItemStack.new(descriptor)
	descriptor = descriptor or {}
	return setmetatable({
		name = descriptor.name,
		count = descriptor.count or 1,
		wear = descriptor.wear or 0,
		metadata = descriptor.metadata or "",
		meta = MockMetaRef.new(copy_table(descriptor.meta or {})),
	}, MockItemStack)
end

function MockItemStack:is_empty()
	return self.name == nil or (self.count or 0) <= 0
end

function MockItemStack:to_table()
	return {
		name = self.name,
		count = self.count,
		wear = self.wear,
		metadata = self.metadata,
		meta = copy_table(self.meta.values),
	}
end

function MockItemStack:get_meta()
	return self.meta
end

_G.ItemStack = function(descriptor)
	return MockItemStack.new(descriptor)
end

local MockInventory = {}
MockInventory.__index = MockInventory

function MockInventory.new(slots, sizes)
	local lists = {}
	for list_name, size in pairs(sizes) do
		local list = {}
		for index = 1, size do
			list[index] = slots[list_name] and slots[list_name][index]
				or MockItemStack.new()
		end
		lists[list_name] = list
	end
	return setmetatable({ lists = lists, sizes = copy_table(sizes) }, MockInventory)
end

function MockInventory:get_size(list_name)
	return self.sizes[list_name] or 0
end

function MockInventory:set_size(list_name, size)
	self.sizes[list_name] = size
	if not self.lists[list_name] then
		self.lists[list_name] = {}
	end
	for index = #self.lists[list_name] + 1, size do
		self.lists[list_name][index] = MockItemStack.new()
	end
end

function MockInventory:get_stack(list_name, index)
	return self.lists[list_name][index]
end

function MockInventory:set_stack(list_name, index, stack)
	self.lists[list_name][index] = stack
	return true
end

function MockInventory:get_lists()
	return self.lists
end

local function stack_fits(list, stack)
	for _, existing in ipairs(list) do
		if not existing:is_empty() and existing.name == stack.name
			and (existing.wear or 0) == (stack.wear or 0)
			and existing.count + stack.count <= 99 then
			return true
		end
	end
	for _, existing in ipairs(list) do
		if existing:is_empty() then
			return true
		end
	end
	return false
end

function MockInventory:room_for_item(list_name, stack)
	local list = self.lists[list_name]
	return list ~= nil and stack_fits(list, stack)
end

function MockInventory:add_item(list_name, stack)
	local list = self.lists[list_name]
	for _, existing in ipairs(list) do
		if not existing:is_empty() and existing.name == stack.name
			and (existing.wear or 0) == (stack.wear or 0)
			and existing.count + stack.count <= 99 then
			existing.count = existing.count + stack.count
			return MockItemStack.new({ name = nil, count = 0 })
		end
	end
	for index, existing in ipairs(list) do
		if existing:is_empty() then
			list[index] = stack
			return MockItemStack.new({ name = nil, count = 0 })
		end
	end
	return MockItemStack.new(stack:to_table())
end

local flush_player_calls = {}
local flush_storage_calls = 0
local mod_storage_data = {}

local mock_mod_storage = {
	get_string = function(_, key)
		return mod_storage_data[key] or ""
	end,
	set_string = function(_, key, value)
		if value == "" then
			mod_storage_data[key] = nil
		else
			mod_storage_data[key] = value
		end
	end,
	get_keys = function()
		local keys = {}
		for key in pairs(mod_storage_data) do
			keys[#keys + 1] = key
		end
		table.sort(keys)
		return keys
	end,
}

local alice_inventory = MockInventory.new({
	main = {
		[1] = MockItemStack.new({ name = "default:wood", count = 10, meta = { description = "Alice wood" } }),
	},
}, { main = 8, trade_escrow_mailbox = 32 })
local bob_inventory = MockInventory.new({
	main = {
		[1] = MockItemStack.new({ name = "default:stone", count = 8, meta = { description = "Bob stone" } }),
	},
}, { main = 8, trade_escrow_mailbox = 32 })

local players = {
	alice = {
		name = "alice",
		inventory = alice_inventory,
		get_player_name = function(self) return self.name end,
		get_inventory = function(self) return self.inventory end,
	},
	bob = {
		name = "bob",
		inventory = bob_inventory,
		get_player_name = function(self) return self.name end,
		get_inventory = function(self) return self.inventory end,
	},
}

local registered = {}
_G.core = {
	get_modpath = function() return root end,
	settings = { get = function() return nil end },
	get_mod_storage = function() return mock_mod_storage end,
	get_connected_players = function() return { players.alice, players.bob } end,
	log = function() end,
	register_on_joinplayer = function(callback) registered.join = callback end,
	register_on_leaveplayer = function(callback) registered.leave = callback end,
	register_allow_player_inventory_action = function(callback) registered.allow = callback end,
	register_on_mods_loaded = function(callback) registered.mods_loaded = callback end,
	register_globalstep = function(callback) registered.globalstep = callback end,
	register_chatcommand = function(name, definition) registered.commands = registered.commands or {}; registered.commands[name] = definition end,
	show_formspec = function() end,
	flush_mod_storage = function() flush_storage_calls = flush_storage_calls + 1; return true end,
	flush_player = function(name) flush_player_calls[#flush_player_calls + 1] = name; return true end,
}
_G.minetest = _G.core

local trade_escrow = dofile(root .. "/init.lua")
registered.mods_loaded()

Test.group("real Luanti adapter")
local command = registered.commands.trade.func
local opened, open_message = command("alice", "open bob")
Test.ok(opened and string.find(open_message, "交易已创建", 1, true), "adapter command opens trade")

local trade_id
for id in pairs(trade_escrow.engine.trades) do
	trade_id = id
end

Test.ok(command("alice", "offer " .. trade_id .. " 1 4"), "adapter offers Alice wood")
Test.ok(command("bob", "offer " .. trade_id .. " 1 5"), "adapter offers Bob stone")
Test.ok(registered.allow(players.alice, "move", nil, {
	from_list = "main", from_index = 1, to_list = "main", to_index = 2, count = 1,
}) == 0, "adapter guard uses ObjectRef player")
Test.ok(command("alice", "confirm " .. trade_id), "Alice confirms through adapter")
local committed, commit_message = command("bob", "confirm " .. trade_id)
Test.ok(committed and string.find(commit_message, "交易完成", 1, true), "Bob confirms through adapter")

Test.ok(alice_inventory:get_stack("main", 1).count == 6, "real InvRef path keeps Alice wood remainder")
Test.ok(alice_inventory:get_stack("main", 1):get_meta():get_string("description") == "Alice wood",
	"real InvRef path preserves metadata")
Test.ok(bob_inventory:get_stack("main", 1).count == 3, "real InvRef path keeps Bob stone remainder")

local alice_received_stone
local bob_received_wood
for _, stack in ipairs(alice_inventory:get_lists().main) do
	if stack.name == "default:stone" and stack.count == 5 then
		alice_received_stone = stack
	end
end
for _, stack in ipairs(bob_inventory:get_lists().main) do
	if stack.name == "default:wood" and stack.count == 4 then
		bob_received_wood = stack
	end
end
Test.ok(alice_received_stone ~= nil, "Alice receives stone through InvRef add_item")
Test.ok(bob_received_wood ~= nil, "Bob receives wood through InvRef add_item")
Test.ok(alice_received_stone:get_meta():get_string("trade_escrow_token") == "",
	"delivery token marker is cleaned after success")
Test.ok(alice_inventory:get_stack("main", 1):get_meta():get_string("trade_escrow_deduct") == "",
	"deduction marker is cleaned after success")
Test.eq(mock_mod_storage.get_keys(mock_mod_storage), {}, "adapter WAL deleted from mod storage")
Test.ok(flush_storage_calls >= 2, "adapter forces mod storage flush at commit and deletion")

local flush_alice = 0
local flush_bob = 0
for _, name in ipairs(flush_player_calls) do
	if name == "alice" then flush_alice = flush_alice + 1 end
	if name == "bob" then flush_bob = flush_bob + 1 end
end
Test.ok(flush_alice > 0 and flush_bob > 0, "adapter forces both player saves")

local second_open = command("alice", "open bob")
local second_id
for id in pairs(trade_escrow.engine.trades) do
	second_id = id
end
Test.ok(second_open and second_id ~= nil, "second adapter trade opens")
Test.ok(command("alice", "offer " .. second_id .. " 1 2"), "second Alice offer")
Test.ok(command("bob", "offer " .. second_id .. " 1 1"), "second Bob offer")
registered.leave(players.alice, false)
local second_status = trade_escrow.engine:status(second_id)
Test.ok(second_status and (second_status.status == "canceled" or second_status.state == "canceled"),
	"real leave callback cancels adapter trade")

Test.summary()
os.exit(Test.failed == 0 and 0 or 1)
