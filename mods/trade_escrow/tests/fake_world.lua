local TOKEN_META_KEY = "trade_escrow_token"

local function deep_copy(value)
	if type(value) ~= "table" then
		return value
	end
	local result = {}
	for key, item in pairs(value) do
		result[key] = deep_copy(item)
	end
	return result
end

local MemoryStorage = {}
MemoryStorage.__index = MemoryStorage

function MemoryStorage.new(events)
	return setmetatable({
		data = {},
		events = events,
		flushes = 0,
		fail_flush = 0,
		last_key = nil,
	}, MemoryStorage)
end

function MemoryStorage:get(key)
	return self.data[key]
end

function MemoryStorage:set(key, value)
	self.data[key] = value
	self.last_key = key
end

function MemoryStorage:delete(key)
	self.data[key] = nil
	self.last_key = key
end

function MemoryStorage:flush()
	self.flushes = self.flushes + 1
	if self.events then
		table.insert(self.events, { type = "storage_flush", key = self.last_key })
	end
	if self.fail_flush > 0 then
		self.fail_flush = self.fail_flush - 1
		return false, "simulated storage flush failure"
	end
	return true
end

function MemoryStorage:keys(prefix)
	local result = {}
	for key in pairs(self.data) do
		if string.sub(key, 1, #prefix) == prefix then
			result[#result + 1] = key
		end
	end
	table.sort(result)
	return result
end

local FakeInventory = {}
FakeInventory.__index = FakeInventory

function FakeInventory.new(players, events)
	return setmetatable({
		players = players or {},
		events = events,
		flush_counts = {},
		fail_flush = {},
		mailbox_enabled = false,
		placement_limit = 4096,
		list_sizes = {},
	}, FakeInventory)
end

function FakeInventory:empty_slot_limit(list_name)
	return self.list_sizes[list_name] or self.placement_limit
end

function FakeInventory:describe_slot(player_name, list_name, slot_index)
	local player = self.players[player_name]
	local list = player and player[list_name]
	local stack = list and list[slot_index]
	return stack and deep_copy(stack) or nil
end

function FakeInventory:player_available(player_name)
	return self.players[player_name] ~= nil
end

function FakeInventory:set_slot(player_name, list_name, slot_index, stack)
	local player = self.players[player_name]
	if not player then
		error("unknown player: " .. tostring(player_name))
	end
	player[list_name] = player[list_name] or {}
	player[list_name][slot_index] = stack and deep_copy(stack) or nil
	if self.events then
		table.insert(self.events, {
			type = "inventory_set",
			player = player_name,
			list = list_name,
			index = slot_index,
		})
	end
	return true
end

local function slot_has_token(stack, token)
	return type(stack) == "table" and type(stack.meta) == "table"
		and stack.meta[TOKEN_META_KEY] == token
end

function FakeInventory:find_token(player_name, token)
	local player = self.players[player_name]
	if not player then
		return nil
	end
	for list_name, list in pairs(player) do
		if type(list) == "table" then
			for slot_index, stack in pairs(list) do
				if slot_has_token(stack, token) then
					return { list = list_name, index = slot_index }
				end
			end
		end
	end
	return nil
end

local function stack_capacity(stack)
	return stack.max_stack or 99
end

local function same_item_for_merge(left, right)
	return left.name == right.name and (left.wear or 0) == (right.wear or 0)
end

function FakeInventory:room_for(player_name, item)
	local player = self.players[player_name]
	local list = player and player.main
	if not list then
		return false
	end
	for _, stack in pairs(list) do
		if type(stack) == "table" and same_item_for_merge(stack, item)
			and (stack.count or 0) + (item.count or 0) <= stack_capacity(stack) then
			return true
		end
	end
	for index = 1, self:empty_slot_limit("main") do
		if list[index] == nil then
			return true
		end
	end
	return false
end

local function find_empty_index(list, limit)
	for index = 1, limit do
		if list[index] == nil then
			return index
		end
	end
	return nil
end

function FakeInventory:give(player_name, item, token)
	local player = self.players[player_name]
	if not player then
		return false, "unknown player"
	end
	player.main = player.main or {}
	local list = player.main
	for index, stack in pairs(list) do
		if type(stack) == "table" and same_item_for_merge(stack, item)
			and (stack.count or 0) + (item.count or 0) <= stack_capacity(stack)
			and not slot_has_token(stack, token) then
			stack.count = (stack.count or 0) + item.count
			return { ok = true, list = "main", index = index, merged = true }
		end
	end
	local empty_index = find_empty_index(list, self:empty_slot_limit("main"))
	if empty_index then
		list[empty_index] = deep_copy(item)
		return { ok = true, list = "main", index = empty_index }
	end
	if self.mailbox_enabled then
		player.mailbox = player.mailbox or {}
		local mailbox_limit = self.list_sizes.mailbox or 32
		local mailbox_index = find_empty_index(player.mailbox, mailbox_limit) or #player.mailbox + 1
		player.mailbox[mailbox_index] = deep_copy(item)
		return { ok = true, list = "mailbox", index = mailbox_index }
	end
	return { ok = false, reason = "inventory_full" }
end

function FakeInventory:flush_player(player_name)
	self.flush_counts[player_name] = (self.flush_counts[player_name] or 0) + 1
	if self.fail_flush[player_name] and self.fail_flush[player_name] > 0 then
		self.fail_flush[player_name] = self.fail_flush[player_name] - 1
		return false, "simulated player flush failure"
	end
	if self.events then
		table.insert(self.events, { type = "player_flush", player = player_name })
	end
	return true
end

local function count_items(players)
	local totals = {}
	for _, player in pairs(players) do
		for list_name, list in pairs(player) do
			if type(list) == "table" then
				for _, stack in pairs(list) do
					if type(stack) == "table" and stack.name then
						totals[stack.name] = (totals[stack.name] or 0) + (stack.count or 0)
					end
				end
			end
		end
	end
	return totals
end

return {
	MemoryStorage = MemoryStorage,
	FakeInventory = FakeInventory,
	deep_copy = deep_copy,
	count_items = count_items,
	TOKEN_META_KEY = TOKEN_META_KEY,
}
