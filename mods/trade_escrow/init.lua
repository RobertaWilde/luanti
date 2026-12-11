local mod_name = "trade_escrow"
local mod_path = core.get_modpath(mod_name) or "."
local Codec = dofile(mod_path .. "/core/codec.lua")
local Engine = dofile(mod_path .. "/core/engine.lua")

local MAILBOX_LIST = "trade_escrow_mailbox"
local MAILBOX_SIZE = tonumber(core.settings:get("trade_escrow_mailbox_size")) or 32
local TRADE_TTL = tonumber(core.settings:get("trade_escrow_ttl")) or 300
local SWEEP_INTERVAL = tonumber(core.settings:get("trade_escrow_sweep_interval")) or 1

local function setting_number(value, default)
	local parsed = tonumber(value)
	if parsed == nil or parsed <= 0 then
		return default
	end
	return parsed
end

TRADE_TTL = setting_number(core.settings:get("trade_escrow_ttl"), 300)
SWEEP_INTERVAL = setting_number(core.settings:get("trade_escrow_sweep_interval"), 1)
MAILBOX_SIZE = setting_number(core.settings:get("trade_escrow_mailbox_size"), 32)

local mod_storage = core.get_mod_storage()

local storage_adapter = {
	get = function(_, key)
		return mod_storage:get_string(key)
	end,
	set = function(_, key, value)
		mod_storage:set_string(key, value)
	end,
	delete = function(_, key)
		mod_storage:set_string(key, "")
	end,
	flush = function()
		if core.flush_mod_storage then
			return core.flush_mod_storage() ~= false
		end
		return true
	end,
	keys = function(_, prefix)
		local result = {}
		for _, key in ipairs(mod_storage:get_keys()) do
			if string.sub(key, 1, #prefix) == prefix then
				result[#result + 1] = key
			end
		end
		return result
	end,
}

local function connected_player(player_name)
	for _, player in ipairs(core.get_connected_players() or {}) do
		if player:get_player_name() == player_name then
			return player
		end
	end
	return nil
end

local function object_player_name(player)
	if type(player) == "table" and type(player.get_player_name) == "function" then
		return player:get_player_name()
	end
	return nil
end

local function describe_stack(stack)
	if stack == nil then
		return nil
	end
	if type(stack) == "table" and type(stack.to_table) == "function" then
		local table_value = stack:to_table()
		if table_value == nil then
			return nil
		end
		return {
			name = table_value.name,
			count = table_value.count,
			wear = table_value.wear or 0,
			metadata = table_value.metadata,
			meta = table_value.meta or {},
		}
	end
	return stack
end

local function materialize_stack(descriptor)
	local table_value = {
		name = descriptor.name,
		count = descriptor.count,
		wear = descriptor.wear or 0,
		meta = descriptor.meta or {},
	}
	if descriptor.metadata ~= nil then
		table_value.metadata = descriptor.metadata
	end
	return ItemStack(table_value)
end

local function ensure_mailbox(inventory)
	if inventory:get_size(MAILBOX_LIST) < MAILBOX_SIZE then
		inventory:set_size(MAILBOX_LIST, MAILBOX_SIZE)
	end
end

local inventory_adapter = {
	player_available = function(_, player_name)
		return connected_player(player_name) ~= nil
	end,
	describe_slot = function(_, player_name, list_name, slot_index)
		local player = connected_player(player_name)
		if not player then
			return nil
		end
		return describe_stack(player:get_inventory():get_stack(list_name, slot_index))
	end,
	set_slot = function(_, player_name, list_name, slot_index, descriptor)
		local player = connected_player(player_name)
		if not player then
			return false, "player offline"
		end
		local inventory = player:get_inventory()
		if descriptor == nil then
			return inventory:set_stack(list_name, slot_index, ItemStack())
		end
		return inventory:set_stack(list_name, slot_index, materialize_stack(descriptor))
	end,
	find_token = function(_, player_name, token)
		local player = connected_player(player_name)
		if not player then
			return nil
		end
		local lists = player:get_inventory():get_lists()
		for list_name, list in pairs(lists) do
			for index, stack in ipairs(list) do
				local meta = stack:get_meta()
				if meta and meta:get_string("trade_escrow_token") == token then
					return { list = list_name, index = index }
				end
			end
		end
		return nil
	end,
	give = function(_, player_name, descriptor, token)
		local player = connected_player(player_name)
		if not player then
			return { ok = false, reason = "player_offline" }
		end
		local inventory = player:get_inventory()
		local stack = materialize_stack(descriptor)
		stack:get_meta():set_string("trade_escrow_token", token)
		if inventory:room_for_item("main", stack) then
			local leftover = inventory:add_item("main", stack)
			if leftover and not leftover:is_empty() then
				return { ok = false, reason = "main_inventory_unexpected_overflow" }
			end
			return { ok = true, list = "main" }
		end
		ensure_mailbox(inventory)
		if inventory:room_for_item(MAILBOX_LIST, stack) then
			local leftover = inventory:add_item(MAILBOX_LIST, stack)
			if leftover and not leftover:is_empty() then
				return { ok = false, reason = "mailbox_unexpected_overflow" }
			end
			return { ok = true, list = MAILBOX_LIST }
		end
		return { ok = false, reason = "main_and_mailbox_full" }
	end,
	flush_player = function(_, player_name)
		if core.flush_player then
			return core.flush_player(player_name) ~= false
		end
		return true
	end,
}

local engine = Engine.new({
	codec = Codec,
	storage = storage_adapter,
	inventory = inventory_adapter,
	now = os.time,
	ttl = TRADE_TTL,
	id_prefix = "trade",
	logger = function(message)
		core.log("warning", "[trade_escrow] " .. tostring(message))
	end,
})

trade_escrow = {
	name = mod_name,
	engine = engine,
	storage = storage_adapter,
	inventory = inventory_adapter,
	mailbox_list = MAILBOX_LIST,
}

core.register_on_mods_loaded(function()
	local ok, result = pcall(function()
		return engine:load_journals()
	end)
	if not ok then
		core.log("error", "[trade_escrow] journal load failed: " .. tostring(result))
	elseif #result.errors > 0 then
		for _, message in ipairs(result.errors) do
			core.log("error", "[trade_escrow] " .. message)
		end
	end
end)

core.register_on_joinplayer(function(player)
	local inventory = player:get_inventory()
	ensure_mailbox(inventory)
	local ok, result = pcall(function()
		return engine:retry_pending()
	end)
	if not ok then
		core.log("error", "[trade_escrow] pending retry failed: " .. tostring(result))
	elseif #result.errors > 0 then
		for _, message in ipairs(result.errors) do
			core.log("warning", "[trade_escrow] " .. message)
		end
	end
end)

core.register_on_leaveplayer(function(player)
	local player_name = object_player_name(player)
	if player_name then
		local ok, canceled = pcall(function()
			return engine:on_disconnect(player_name)
		end)
		if not ok then
			core.log("error", "[trade_escrow] disconnect cleanup failed: " .. tostring(canceled))
		end
	end
end)

core.register_allow_player_inventory_action(function(player, action, _, info)
	local player_name = object_player_name(player)
	if not player_name then
		return nil
	end
	return engine:allow_inventory_action(player_name, action, info)
end)

local function parse_parameters(parameter)
	local arguments = {}
	for word in string.gmatch(parameter or "", "%S+") do
		arguments[#arguments + 1] = word
	end
	return arguments
end

local function format_status(status)
	if not status then
		return "交易不存在"
	end
	local lines = {
		"交易 " .. tostring(status.id) .. "：" .. tostring(status.state),
		"参与玩家：" .. table.concat(status.players or {}, "、"),
	}
	for side_key in ipairs({ "A", "B" }) do
		local offer = status.offers and status.offers[side_key]
		if offer then
			lines[#lines + 1] = string.format("%s 报价 %s ×%d，确认=%s，槽位 %s:%s",
				offer.player, offer.item.name, offer.item.count,
				tostring(offer.confirmed), offer.slot.list, tostring(offer.slot.index))
		end
	end
	return table.concat(lines, "\n")
end

core.register_chatcommand("trade", {
	params = "open <玩家> | offer <交易ID> <槽位> [数量] | confirm <交易ID> | cancel <交易ID> | status <交易ID> | mailbox",
	description = "创建和确认断线可恢复的物品交易；满包物品进入 trade_escrow_mailbox",
	func = function(player_name, parameter)
		local arguments = parse_parameters(parameter)
		local action = arguments[1]
		if action == "open" then
			local partner = arguments[2]
			local result, error_message = engine:open_trade(player_name, partner)
			if not result then
				return false, error_message
			end
			return true, "交易已创建 " .. result.trade_id .. "；双方用 /trade offer "
				.. result.trade_id .. " <槽位> [数量] 报价，再用 /trade confirm " .. result.trade_id .. " 确认"
		elseif action == "offer" then
			local trade_id = arguments[2]
			local slot_index = tonumber(arguments[3])
			local offered_count = arguments[4] and tonumber(arguments[4]) or nil
			local result, error_message = engine:offer(trade_id, player_name, "main", slot_index, offered_count)
			if not result then
				return false, error_message
			end
			return true, "报价已记录，槽位 " .. tostring(slot_index) .. " 已锁定"
		elseif action == "confirm" then
			local trade_id = arguments[2]
			local result, error_message = engine:confirm(trade_id, player_name)
			if not result then
				return false, error_message
			end
			if result.status == "committed" then
				return true, "交易完成：物品已交付并刷盘"
			end
			if result.repeated then
				return true, "该交易已经完成，未重复扣减"
			end
			return true, "已确认，等待另一方确认"
		elseif action == "cancel" then
			local result, error_message = engine:cancel(arguments[2], "player_command", player_name)
			if not result then
				return false, error_message
			end
			return true, "交易已取消，锁定槽位已释放"
		elseif action == "status" then
			local status = engine:status(arguments[2], player_name)
			if not status then
				return false, "交易不存在或你不是参与者"
			end
			return true, format_status(status)
		elseif action == "mailbox" then
			local formspec = "size[8,5]"
				.. "label[0,0;交易邮箱（主背包满时的交付物）]"
				.. "list[current_player;" .. MAILBOX_LIST .. ";0,0.8;8,3;]"
				.. "listring[current_player;" .. MAILBOX_LIST .. "]"
				.. "listring[current_player;main]"
			core.show_formspec(player_name, "trade_escrow:mailbox", formspec)
			return true, "已打开交易邮箱"
		end
		return false, "用法：/trade open <玩家> | offer <交易ID> <槽位> [数量] | confirm <交易ID> | cancel <交易ID> | status <交易ID> | mailbox"
	end,
})

local sweep_accumulator = 0
local retry_accumulator = 0
core.register_globalstep(function(dtime)
	sweep_accumulator = sweep_accumulator + dtime
	retry_accumulator = retry_accumulator + dtime
	if sweep_accumulator >= SWEEP_INTERVAL then
		sweep_accumulator = 0
		local ok, result = pcall(function()
			return engine:sweep()
		end)
		if not ok then
			core.log("error", "[trade_escrow] sweep failed: " .. tostring(result))
		end
	end
	if retry_accumulator >= 5 then
		retry_accumulator = 0
		local ok, result = pcall(function()
			return engine:retry_pending()
		end)
		if not ok then
			core.log("error", "[trade_escrow] pending retry failed: " .. tostring(result))
		elseif #result.errors > 0 then
			for _, message in ipairs(result.errors) do
				core.log("warning", "[trade_escrow] " .. message)
			end
		end
	end
end)

return trade_escrow
