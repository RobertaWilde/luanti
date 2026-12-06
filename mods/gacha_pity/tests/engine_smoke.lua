-- Smoke test that drives the full mod through a mocked minetest global,
-- exercising joinplayer hooks, chat commands and settings exactly as the
-- real engine would load them.

local ROOT = arg and arg[0] and arg[0]:match("^(.*)/[^/]+$") or "tests"
local MOD = ROOT:match("(.*)/tests$") or ROOT

local passed, failed = 0, 0
local function check(name, ok, detail)
	if ok then
		passed = passed + 1
		print("  ok - " .. name)
	else
		failed = failed + 1
	print("  FAIL - " .. name .. (detail and " :: " .. detail or ""))
	end
end

-- ---- Mock engine ---------------------------------------------------------

local join_hooks, leave_hooks, loaded_hooks, chatcommands = {}, {}, {}, {}
local player_kv = {}

local function make_player(name)
	local kv = {}
	player_kv[name] = kv
	return {
		get_player_name = function() return name end,
		get_meta = function()
			return {
				get_string = function(_, key) return kv[key] or "" end,
				set_string = function(_, key, value)
					kv[key] = (value ~= "" and value) or nil
				end,
			}
		end,
		is_player = function() return true end,
	}
end

minetest = {
	settings = {
		get = function(_, key)
			return ({
				gacha_pity_threshold = "90",
				gacha_pity_top_rarity = "top",
				gacha_pity_default_category = "default",
			})[key]
		end,
	},
	register_on_joinplayer = function(fn) join_hooks[#join_hooks + 1] = fn end,
	register_on_leaveplayer = function(fn) leave_hooks[#leave_hooks + 1] = fn end,
	register_on_mods_loaded = function(fn) loaded_hooks[#loaded_hooks + 1] = fn end,
	register_chatcommand = function(name, def) chatcommands[name] = def end,
	get_connected_players = function() return {} end,
	get_player_by_name = function() return nil end,
}

function minetest.get_modpath() return MOD end

-- Load the mod the same way init.lua does.
dofile(MOD .. "/init.lua")

local gacha_pity = rawget(_G, "gacha_pity")

-- ---- Lifecycle -----------------------------------------------------------

print("[engine lifecycle]")
check("join hook registered", #join_hooks == 1)
check("leave hook registered", #leave_hooks == 1)
check("mods_loaded hook registered", #loaded_hooks == 1)
check("chat commands registered",
	chatcommands.gacha_draw and chatcommands.gacha_table and chatcommands.gacha_reset)

local player = make_player("engine_alice")
join_hooks[1](player)
check("attach via joinplayer", gacha_pity._sessions.engine_alice ~= nil)

-- ---- Chat commands -------------------------------------------------------

print("[chat commands]")
local ok, message = chatcommands.gacha_draw.func("engine_alice", "banner_alpha")
check("gacha_draw succeeds", ok == true, tostring(message))
check("draw message carries count", tostring(message):find("count=1") ~= nil, message)

local ok2, table_message = chatcommands.gacha_table.func("engine_alice")
check("gacha_table renders header",
	ok2 and table_message:find("player | category | cumulative_count | last_output") ~= nil)
check("gacha_table shows weapon row", table_message:find("weapon") ~= nil)

local ok3, reset_message = chatcommands.gacha_reset.func("engine_alice", "weapon")
check("category reset", ok3 and reset_message:find("weapon") ~= nil)
check("row gone after reset", #gacha_pity.get_table("engine_alice") == 0)

chatcommands.gacha_draw.func("engine_alice", "banner_alpha")
chatcommands.gacha_draw.func("engine_alice", "mount_banner")
local ok4, full_reset = chatcommands.gacha_reset.func("engine_alice", "")
check("full reset", ok4 and full_reset:find("all") ~= nil)
check("table empty after full reset", #gacha_pity.get_table("engine_alice") == 0)

local ok5, err = chatcommands.gacha_draw.func("engine_alice", "nonexistent_pool")
check("unknown pool rejected", ok5 == false and err:find("unknown pool") ~= nil)

leave_hooks[1](player)
check("detach via leaveplayer", gacha_pity._sessions.engine_alice == nil)

print(("\n%d passed, %d failed"):format(passed, failed))
os.exit(failed == 0 and 0 or 1)
