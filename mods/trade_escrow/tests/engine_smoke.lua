local script_path = arg[0] or ""
local root = script_path:match("^(.*)/tests/[^/]+$") or "mods/trade_escrow"
package.path = root .. "/?.lua;" .. root .. "/core/?.lua;" .. package.path

local Test = dofile(root .. "/tests/test_util.lua")
local FakeWorld = dofile(root .. "/tests/fake_world.lua")

local registered = { commands = {}, hooks = {} }
local logs = {}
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

_G.core = {
	get_modpath = function()
		return root
	end,
	settings = {
		get = function()
			return nil
		end,
		get_bool = function(_, _, default)
			return default
		end,
	},
	get_mod_storage = function()
		return mock_mod_storage
	end,
	get_connected_players = function()
		return {}
	end,
	log = function(level, message)
		logs[#logs + 1] = { level = level, message = message }
	end,
	register_on_joinplayer = function(callback)
		registered.join = callback
	end,
	register_on_leaveplayer = function(callback)
		registered.leave = callback
	end,
	register_allow_player_inventory_action = function(callback)
		registered.allow = callback
	end,
	register_on_mods_loaded = function(callback)
		registered.mods_loaded = callback
	end,
	register_globalstep = function(callback)
		registered.globalstep = callback
	end,
	register_chatcommand = function(name, definition)
		registered.commands[name] = definition
	end,
	show_formspec = function(player_name, form_name, spec)
		registered.formspec = { player = player_name, name = form_name, spec = spec }
	end,
	flush_mod_storage = function()
		return true
	end,
	flush_player = function()
		return true
	end,
}
_G.minetest = _G.core

local trade_escrow = dofile(root .. "/init.lua")

Test.group("mod wiring")
Test.ok(type(trade_escrow) == "table" and trade_escrow.engine ~= nil, "mod exposed API")
Test.ok(type(registered.join) == "function", "join hook registered")
Test.ok(type(registered.leave) == "function", "leave hook registered")
Test.ok(type(registered.allow) == "function", "inventory guard registered")
Test.ok(type(registered.globalstep) == "function", "global step registered")
Test.ok(type(registered.mods_loaded) == "function", "mods-loaded recovery hook registered")
Test.ok(type(registered.commands.trade) == "table"
	and type(registered.commands.trade.func) == "function", "trade command registered")

local function make_world()
	local events = {}
	local players = {
		alice = {
			main = {
				[1] = { name = "default:wood", count = 10, wear = 0, meta = { description = "Alice wood" } },
				[2] = { name = "default:dirt", count = 32, wear = 0, meta = {} },
			},
			mailbox = {},
		},
		bob = {
			main = {
				[1] = { name = "default:stone", count = 8, wear = 0, meta = { description = "Bob stone" } },
				[2] = { name = "default:dirt", count = 32, wear = 0, meta = {} },
			},
			mailbox = {},
		},
	}
	local storage = FakeWorld.MemoryStorage.new(events)
	local inventory = FakeWorld.FakeInventory.new(players, events)
	return { players = players, storage = storage, inventory = inventory }
end

local world = make_world()
trade_escrow.engine.storage = world.storage
trade_escrow.engine.inventory = world.inventory

local function command(player_name, parameter)
	return registered.commands.trade.func(player_name, parameter)
end

Test.group("commands")
local opened, open_message = command("alice", "open bob")
Test.ok(opened == true and string.find(open_message, "交易已创建", 1, true) ~= nil, "trade opens")

local trade_id
for id in pairs(trade_escrow.engine.trades) do
	trade_id = id
end
Test.ok(type(trade_id) == "string", "trade id available")

local offer_alice, offer_message_alice = command("alice", "offer " .. trade_id .. " 1 4")
Test.ok(offer_alice == true and offer_message_alice ~= nil, "alice offer command")

local offer_bob, offer_message_bob = command("bob", "offer " .. trade_id .. " 1 5")
Test.ok(offer_bob == true and offer_message_bob ~= nil, "bob offer command")

local blocked = registered.allow(
	{ get_player_name = function() return "alice" end },
	"move",
	nil,
	{ from_list = "main", from_index = 1, to_list = "main", to_index = 2, count = 1 }
)
Test.ok(blocked == 0, "inventory guard blocks locked slot")

local confirm_alice = command("alice", "confirm " .. trade_id)
Test.ok(confirm_alice == true, "alice confirmation")

local confirm_bob, commit_message = command("bob", "confirm " .. trade_id)
Test.ok(confirm_bob == true and string.find(commit_message, "交易完成", 1, true) ~= nil,
	"bob confirmation commits")

Test.ok(world.players.alice.main[1].count == 6, "alice remainder is correct")
Test.ok(world.players.bob.main[1].count == 3, "bob remainder is correct")
Test.ok(trade_escrow.engine:is_locked("alice", "main", 1) == nil,
	"slot lock index cleared after commit")
Test.eq(world.storage:keys("trade:"), {}, "journal storage empty")
Test.ok((world.storage.flushes or 0) > 0
	and (world.inventory.flush_counts.alice or 0) > 0
	and (world.inventory.flush_counts.bob or 0) > 0, "journal and players were flushed")

local mailbox_ok = command("alice", "mailbox")
Test.ok(mailbox_ok == true and registered.formspec ~= nil
	and string.find(registered.formspec.spec, trade_escrow.mailbox_list, 1, true) ~= nil,
	"mailbox formspec command works")

Test.group("disconnect rollback through hook")
local disconnect_world = make_world()
trade_escrow.engine.storage = disconnect_world.storage
trade_escrow.engine.inventory = disconnect_world.inventory

local disconnect_open = command("alice", "open bob")
local disconnect_id
for id in pairs(trade_escrow.engine.trades) do
	disconnect_id = id
end
Test.ok(disconnect_open == true and type(disconnect_id) == "string", "second trade opened")
Test.ok(command("alice", "offer " .. disconnect_id .. " 1 4") == true, "disconnect trade alice offer")
Test.ok(command("bob", "offer " .. disconnect_id .. " 1 5") == true, "disconnect trade bob offer")

registered.leave({ get_player_name = function() return "alice" end }, false)
local status = trade_escrow.engine:status(disconnect_id)
Test.ok(status and (status.state == "canceled" or status.status == "canceled"),
	"disconnect cancels open trade")
Test.ok(disconnect_world.players.alice.main[1].count == 10, "disconnect restores count")
Test.ok(disconnect_world.players.alice.main[1].meta.description == "Alice wood",
	"disconnect restores metadata")
Test.ok(trade_escrow.engine:is_locked("alice", "main", 1) == nil,
	"slot lock index cleared after disconnect")

Test.group("periodic hook and recovery hook")
local sweep_count = trade_escrow.engine.stats.swept
registered.globalstep(1.0)
Test.ok(trade_escrow.engine.stats.swept > sweep_count, "global step runs idle sweeps")

local mods_loaded_ok, mods_loaded_error = pcall(registered.mods_loaded)
Test.ok(mods_loaded_ok, "mods-loaded journal load runs without error"
	.. (mods_loaded_ok and "" or ": " .. tostring(mods_loaded_error)))

local invalid_command = command("alice", "not-a-command")
Test.ok(invalid_command == false, "invalid command returns usage failure")

Test.summary()
os.exit(Test.failed == 0 and 0 or 1)
