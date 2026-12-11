local Engine = {}
Engine.__index = Engine

local TOKEN_META_KEY = "trade_escrow_token"
local DEDUCT_META_KEY = "trade_escrow_deduct"
local LOCK_SEPARATOR = "\31"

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

local function lock_key(player, list_name, index)
	return table.concat({ tostring(player), tostring(list_name), tostring(index) }, LOCK_SEPARATOR)
end

local function normalize_meta(meta)
	if type(meta) ~= "table" then
		return {}
	end
	return deep_copy(meta)
end

local function metadata_identity(meta)
	local normalized = normalize_meta(meta)
	normalized[TOKEN_META_KEY] = nil
	return normalized
end

local function same_stack_identity(left, right)
	if type(left) ~= "table" or type(right) ~= "table" then
		return false
	end
	if left.name ~= right.name or (left.wear or 0) ~= (right.wear or 0) then
		return false
	end
	local left_meta = metadata_identity(left.meta)
	local right_meta = metadata_identity(right.meta)
	local encoded_left = {}
	local encoded_right = {}
	for key, value in pairs(left_meta) do
		encoded_left[tostring(key)] = tostring(value)
	end
	for key, value in pairs(right_meta) do
		encoded_right[tostring(key)] = tostring(value)
	end
	for key, value in pairs(encoded_left) do
		if encoded_right[key] ~= value then
			return false
		end
	end
	for key, value in pairs(encoded_right) do
		if encoded_left[key] ~= value then
			return false
		end
	end
	return true
end

local function heap_should_swap(heap, left, right)
	return heap[left].deadline < heap[right].deadline
end

function Engine.new(dependencies)
	local self = setmetatable({}, Engine)
	dependencies = dependencies or {}
	self.dependencies = dependencies
	self.codec = dependencies.codec
	self.storage = dependencies.storage
	self.inventory = dependencies.inventory
	if not self.codec or not self.storage or not self.inventory then
		error("Engine.new requires codec, storage and inventory adapters")
	end
	self.clock = dependencies.now or os.time
	self.ttl = dependencies.ttl or 300
	self.id_prefix = dependencies.id_prefix or "trade"
	self.faults = dependencies.faults or {}
	self.logger = dependencies.logger or function() end
	self.sequence = 0
	self.trades = {}
	self.player_trades = {}
	self.locks = {}
	self.deadline_heap = {}
	self.pending_commits = {}
	self.completed = {}
	self.stats = {
		opened = 0,
		offers = 0,
		confirmations = 0,
		committed = 0,
		cancelled = 0,
		recovered = 0,
		swept = 0,
		retried = 0,
	}
	return self
end

function Engine:now()
	return self.clock()
end

function Engine:_fault(point)
	local fault = self.faults[point]
	if fault then
		fault(self, point)
	end
end

function Engine:_new_id()
	if self.dependencies and self.dependencies.new_id then
		return self.dependencies.new_id(self)
	end
	self.sequence = self.sequence + 1
	return string.format("%s-%d-%d-%d", self.id_prefix, self:now(), self.sequence,
		math.random(1, 1000000000))
end

function Engine:_storage_key(trade_id)
	return "trade:" .. tostring(trade_id)
end

function Engine:_persist(trade)
	local encoded = self.codec.encode(trade)
	self.storage:set(self:_storage_key(trade.id), encoded)
	local ok, error_message = self.storage:flush()
	if ok == false then
		error(error_message or "trade storage flush failed")
	end
end

function Engine:_save_state(trade, durable)
	local encoded = self.codec.encode(trade)
	self.storage:set(self:_storage_key(trade.id), encoded)
	if durable ~= false then
		local ok, error_message = self.storage:flush()
		if ok == false then
			error(error_message or "trade storage flush failed")
		end
	end
end

function Engine:_delete_persisted(trade_id)
	self.storage:delete(self:_storage_key(trade_id))
	local ok, error_message = self.storage:flush()
	if ok == false then
		error(error_message or "trade storage deletion flush failed")
	end
end

function Engine:_heap_push(entry)
	local heap = self.deadline_heap
	heap[#heap + 1] = entry
	local index = #heap
	while index > 1 do
		local parent = math.floor(index / 2)
		if not heap_should_swap(heap, index, parent) then
			break
		end
		heap[parent], heap[index] = heap[index], heap[parent]
		index = parent
	end
end

function Engine:_heap_pop()
	local heap = self.deadline_heap
	if #heap == 0 then
		return nil
	end
	local root = heap[1]
	local last = table.remove(heap)
	if #heap > 0 then
		heap[1] = last
		local index = 1
		while true do
			local left = index * 2
			local right = left + 1
			local smallest = index
			if left <= #heap and heap_should_swap(heap, left, smallest) then
				smallest = left
			end
			if right <= #heap and heap_should_swap(heap, right, smallest) then
				smallest = right
			end
			if smallest == index then
				break
			end
			heap[index], heap[smallest] = heap[smallest], heap[index]
			index = smallest
		end
	end
	return root
end

function Engine:_index_trade(trade)
	self.trades[trade.id] = trade
	for _, side in pairs(trade.sides) do
		self.player_trades[side.player] = self.player_trades[side.player] or {}
		self.player_trades[side.player][trade.id] = true
		if side.slot and side.item then
			self.locks[lock_key(side.player, side.slot.list, side.slot.index)] = trade.id
		end
	end
	self:_heap_push({ deadline = trade.expires_at, id = trade.id })
end

function Engine:_unindex_trade(trade)
	self.trades[trade.id] = nil
	for _, side in pairs(trade.sides) do
		local player_index = self.player_trades[side.player]
		if player_index then
			player_index[trade.id] = nil
		end
		if side.slot then
			self.locks[lock_key(side.player, side.slot.list, side.slot.index)] = nil
		end
	end
end

function Engine:_side_for_player(trade, player_name)
	for side_key, side in pairs(trade.sides) do
		if side.player == player_name then
			return side_key, side
		end
	end
	return nil, nil
end

function Engine:_delivery_token(trade_id, operation)
	return tostring(trade_id) .. ":delivery:" .. operation
end

function Engine:open_trade(initiator, partner, options)
	options = options or {}
	if type(initiator) ~= "string" or initiator == "" then
		return nil, "initiator name is required"
	end
	if type(partner) ~= "string" or partner == "" then
		return nil, "partner name is required"
	end
	if initiator == partner then
		return nil, "a trade requires two different players"
	end
	local ttl = options.ttl or self.ttl
	if type(ttl) ~= "number" or ttl <= 0 then
		return nil, "trade ttl must be a positive number"
	end
	local trade_id = options.id or self:_new_id()
	if self.trades[trade_id] then
		return nil, "trade already exists: " .. tostring(trade_id)
	end
	local now = self:now()
	local trade = {
		version = 1,
		id = trade_id,
		state = "open",
		created_at = now,
		expires_at = now + ttl,
		sides = {
			A = { player = initiator, slot = nil, item = nil, offered = false, confirmed = false },
			B = { player = partner, slot = nil, item = nil, offered = false, confirmed = false },
		},
		commit = nil,
	}
	self:_index_trade(trade)
	local ok, error_message = pcall(function()
		self:_save_state(trade, false)
	end)
	if not ok then
		self:_unindex_trade(trade)
		return nil, error_message
	end
	self.stats.opened = self.stats.opened + 1
	return { ok = true, trade_id = trade_id, expires_at = trade.expires_at }
end

function Engine:offer(trade_id, player_name, list_name, slot_index, offered_count)
	local trade = self.trades[trade_id]
	if not trade then
		return nil, "unknown trade"
	end
	if trade.state ~= "open" then
		return nil, "trade is not open"
	end
	local side_key, side = self:_side_for_player(trade, player_name)
	if not side_key then
		return nil, "player is not part of this trade"
	end
	if side.offered then
		return nil, "offer already recorded"
	end
	if type(list_name) ~= "string" or list_name == "" then
		return nil, "inventory list is required"
	end
	if type(slot_index) ~= "number" or slot_index < 1 or slot_index % 1 ~= 0 then
		return nil, "inventory slot must be a positive integer"
	end
	local current = self.inventory:describe_slot(player_name, list_name, slot_index)
	if type(current) ~= "table" or not current.name or (current.count or 0) <= 0 then
		return nil, "selected slot is empty"
	end
	local count = offered_count or current.count
	if type(count) ~= "number" or count < 1 or count % 1 ~= 0 or count > current.count then
		return nil, "offer count must be a positive integer not larger than the stack"
	end
	local current_lock = self.locks[lock_key(player_name, list_name, slot_index)]
	if current_lock and current_lock ~= trade_id then
		return nil, "slot is locked by another trade"
	end
	side.slot = { list = list_name, index = slot_index }
	local offered_item = deep_copy(current)
	offered_item.count = count
	side.item = offered_item
	side.source_count = current.count
	side.offer_count = count
	side.offered = true
	self.locks[lock_key(player_name, list_name, slot_index)] = trade_id
	local ok, error_message = pcall(function()
		self:_save_state(trade, false)
	end)
	if not ok then
		side.slot = nil
		side.item = nil
		side.offered = false
		self.locks[lock_key(player_name, list_name, slot_index)] = nil
		return nil, error_message
	end
	self.stats.offers = self.stats.offers + 1
	return { ok = true, trade_id = trade_id, side = side_key }
end

function Engine:_slot_still_contains_offer(current, expected)
	if type(current) ~= "table" then
		return false
	end
	if not same_stack_identity(current, expected) then
		return false
	end
	return (current.count or 0) >= (expected.count or 0)
end

function Engine:_deduct_side(trade, side_key)
	local side = trade.sides[side_key]
	local slot = side.slot
	local expected = side.item
	local deduction_token = trade.commit.tokens["deduct_" .. side_key]
	local current = self.inventory:describe_slot(side.player, slot.list, slot.index)
	if type(current) == "table" and type(current.meta) == "table"
		and current.meta[DEDUCT_META_KEY] == deduction_token then
		self.logger("deduction marker already present for trade " .. trade.id .. " side " .. side_key)
		return true
	end
	if current == nil and side.source_count == side.offer_count then
		self.logger("full source stack already removed for trade " .. trade.id .. " side " .. side_key)
		return true
	end
	if self:_slot_still_contains_offer(current, expected) then
		local remaining_count = current.count - expected.count
		if remaining_count < 0 then
			return false, "offered stack changed before deduction"
		end
		if remaining_count == 0 then
			self.inventory:set_slot(side.player, slot.list, slot.index, nil)
		else
			local remainder = deep_copy(current)
			remainder.count = remaining_count
			remainder.meta = normalize_meta(remainder.meta)
			remainder.meta[DEDUCT_META_KEY] = deduction_token
			self.inventory:set_slot(side.player, slot.list, slot.index, remainder)
		end
		self:_fault("after_deduct_" .. side_key .. "_mutation")
		return true
	end
	if current and same_stack_identity(current, expected) and (current.count or 0) < expected.count then
		self.logger("deduction already applied for trade " .. trade.id .. " side " .. side_key)
		return true
	end
	if current == nil then
		self.logger("source slot already empty for trade " .. trade.id .. " side " .. side_key)
		return true
	end
	return false, "source slot does not match persisted offer"
end

function Engine:_deliver_to_player(trade, operation, recipient, offered_item)
	local token = trade.commit.tokens[operation]
	local existing = self.inventory:find_token(recipient, token)
	if existing then
		return true
	end
	local delivery = deep_copy(offered_item)
	delivery.meta = normalize_meta(delivery.meta)
	delivery.meta[TOKEN_META_KEY] = token
	local result = self.inventory:give(recipient, delivery, token)
	if result == false then
		return false, "delivery failed for " .. recipient
	end
	if type(result) == "table" and result.ok == false then
		return false, result.reason or "delivery failed for " .. recipient
	end
	trade.commit.locations = trade.commit.locations or {}
	trade.commit.locations[operation] = type(result) == "table" and result or nil
	self:_fault("after_deliver_" .. operation .. "_mutation")
	return true
end

function Engine:_flush_player(trade, player_name)
	local ok, error_message = self.inventory:flush_player(player_name)
	if ok == false then
		return false, error_message or ("player flush failed: " .. player_name)
	end
	return true
end

function Engine:_strip_internal_markers(trade)
	local commit = trade.commit
	local changed_players = {}
	for side_key, side in pairs(trade.sides) do
		local token = commit.tokens["deduct_" .. side_key]
		local slot = side.slot
		local stack = self.inventory:describe_slot(side.player, slot.list, slot.index)
		if type(stack) == "table" and type(stack.meta) == "table"
			and stack.meta[DEDUCT_META_KEY] == token then
			stack.meta[DEDUCT_META_KEY] = nil
			self.inventory:set_slot(side.player, slot.list, slot.index, stack)
			changed_players[side.player] = true
		end
	end

	for operation, location in pairs(commit.locations or {}) do
		local recipient = operation == "deliver_to_A" and trade.sides.A.player or trade.sides.B.player
		local token = commit.tokens[operation]
		local target = location
		if type(target) ~= "table" or not target.list or not target.index then
			target = self.inventory:find_token(recipient, token)
		end
		if target and target.list and target.index then
			local stack = self.inventory:describe_slot(recipient, target.list, target.index)
			if type(stack) == "table" and type(stack.meta) == "table"
				and stack.meta[TOKEN_META_KEY] == token then
				stack.meta[TOKEN_META_KEY] = nil
				self.inventory:set_slot(recipient, target.list, target.index, stack)
				changed_players[recipient] = true
			end
		end
	end
	for player_name in pairs(changed_players) do
		local ok, error_message = self.inventory:flush_player(player_name)
		if ok == false then
			return false, error_message or ("marker cleanup flush failed: " .. player_name)
		end
	end
	return true
end

function Engine:_run_phase(trade, done_key, action, flush_players)
	local commit = trade.commit
	if commit.done[done_key] then
		return true
	end
	local ok, error_message = action()
	if ok == false then
		return false, error_message
	end
	for _, player_name in ipairs(flush_players or {}) do
		local flushed, flush_error = self:_flush_player(trade, player_name)
		if not flushed then
			return false, flush_error
		end
	end
	commit.done[done_key] = true
	self:_fault("after_phase_" .. done_key)
	return true
end

function Engine:_finalize(trade)
	if trade.state ~= "committing" or type(trade.commit) ~= "table" then
		return false, "trade is not committing"
	end
	if self.inventory.player_available then
		for _, side in pairs(trade.sides) do
			if not self.inventory:player_available(side.player) then
				return false, "player offline: " .. side.player
			end
		end
	end
	local commit = trade.commit
	commit.done = commit.done or {}
	commit.tokens = commit.tokens or {}
	commit.tokens.deduct_A = commit.tokens.deduct_A or self:_delivery_token(trade.id, "deduct_A")
	commit.tokens.deduct_B = commit.tokens.deduct_B or self:_delivery_token(trade.id, "deduct_B")
	commit.tokens.deliver_to_A = commit.tokens.deliver_to_A or self:_delivery_token(trade.id, "A")
	commit.tokens.deliver_to_B = commit.tokens.deliver_to_B or self:_delivery_token(trade.id, "B")

	local phases = {
		{
			key = "deduct_A",
			action = function() return self:_deduct_side(trade, "A") end,
		},
		{
			key = "deduct_B",
			action = function() return self:_deduct_side(trade, "B") end,
		},
		{
			key = "deliver_to_A",
			action = function()
				return self:_deliver_to_player(trade, "deliver_to_A", trade.sides.A.player, trade.sides.B.item)
			end,
		},
		{
			key = "deliver_to_B",
			action = function()
				return self:_deliver_to_player(trade, "deliver_to_B", trade.sides.B.player, trade.sides.A.item)
			end,
		},
		{ key = "flush_A", action = function() return self:_flush_player(trade, trade.sides.A.player) end },
		{ key = "flush_B", action = function() return self:_flush_player(trade, trade.sides.B.player) end },
		{ key = "strip_markers", action = function() return self:_strip_internal_markers(trade) end },
	}

	for _, phase in ipairs(phases) do
		local ok, error_message = self:_run_phase(trade, phase.key, phase.action, phase.flush_players)
		if not ok then
			self.pending_commits[trade.id] = true
			return false, error_message
		end
	end

	local receipt = {
		ok = true,
		trade_id = trade.id,
		status = "committed",
		at = self:now(),
		players = { trade.sides.A.player, trade.sides.B.player },
	}
	self.completed[trade.id] = receipt
	self:_delete_persisted(trade.id)
	self:_unindex_trade(trade)
	self.pending_commits[trade.id] = nil
	self.stats.committed = self.stats.committed + 1
	return receipt
end

function Engine:_commit(trade)
	trade.state = "committing"
	trade.commit = {
		done = {},
		tokens = {
			deduct_A = self:_delivery_token(trade.id, "deduct_A"),
			deduct_B = self:_delivery_token(trade.id, "deduct_B"),
			deliver_to_A = self:_delivery_token(trade.id, "A"),
			deliver_to_B = self:_delivery_token(trade.id, "B"),
		},
	}
	self:_persist(trade)
	self:_fault("after_commit_journal")
	return self:_finalize(trade)
end

function Engine:confirm(trade_id, player_name)
	local trade = self.trades[trade_id]
	if not trade then
		if self.completed[trade_id] then
			local receipt = deep_copy(self.completed[trade_id])
			receipt.repeated = true
			return receipt
		end
		return nil, "unknown trade"
	end
	if trade.state == "committing" then
		return self:_finalize(trade)
	end
	if trade.state ~= "open" then
		return nil, "trade is not open"
	end
	local _, side = self:_side_for_player(trade, player_name)
	if not side then
		return nil, "player is not part of this trade"
	end
	if not trade.sides.A.offered or not trade.sides.B.offered then
		return nil, "both offers are required before confirmation"
	end
	side.confirmed = true
	self.stats.confirmations = self.stats.confirmations + 1
	self:_save_state(trade, false)
	if trade.sides.A.confirmed and trade.sides.B.confirmed then
		return self:_commit(trade)
	end
	return { ok = true, status = "waiting_other", trade_id = trade_id, confirmed_by = player_name }
end

function Engine:cancel(trade_id, reason, requester)
	local trade = self.trades[trade_id]
	if not trade then
		if self.completed[trade_id] then
			return deep_copy(self.completed[trade_id])
		end
		return nil, "unknown trade"
	end
	if trade.state == "committing" then
		return self:_finalize(trade)
	end
	if requester then
		local _, side = self:_side_for_player(trade, requester)
		if not side then
			return nil, "player is not part of this trade"
		end
	end
	local receipt = {
		ok = true,
		trade_id = trade_id,
		status = "canceled",
		reason = reason or "canceled",
		at = self:now(),
	}
	self:_delete_persisted(trade_id)
	self:_unindex_trade(trade)
	self.completed[trade_id] = receipt
	self.stats.cancelled = self.stats.cancelled + 1
	return receipt
end

function Engine:on_disconnect(player_name)
	local player_index = self.player_trades[player_name]
	if not player_index then
		return 0
	end
	local trade_ids = {}
	for trade_id in pairs(player_index) do
		trade_ids[#trade_ids + 1] = trade_id
	end
	local canceled = 0
	for _, trade_id in ipairs(trade_ids) do
		local result = self:cancel(trade_id, "disconnect")
		if result and result.ok and result.status == "canceled" then
			canceled = canceled + 1
		end
	end
	return canceled
end

function Engine:sweep(current_time)
	local now_time = current_time or self:now()
	local canceled = 0
	while #self.deadline_heap > 0 do
		local entry = self.deadline_heap[1]
		if entry.deadline > now_time then
			break
		end
		self:_heap_pop()
		local trade = self.trades[entry.id]
		if trade and trade.state == "open" and trade.expires_at <= now_time then
			local result = self:cancel(entry.id, "timeout")
			if result and result.ok then
				canceled = canceled + 1
			end
		end
	end
	self.stats.swept = self.stats.swept + 1
	return canceled
end

function Engine:retry_pending()
	local trade_ids = {}
	for trade_id in pairs(self.pending_commits) do
		trade_ids[#trade_ids + 1] = trade_id
	end
	local completed = 0
	local errors = {}
	for _, trade_id in ipairs(trade_ids) do
		local trade = self.trades[trade_id]
		if not trade then
			self.pending_commits[trade_id] = nil
		else
			self.stats.retried = self.stats.retried + 1
			local ok, result = self:_finalize(trade)
			if ok then
				completed = completed + 1
			else
				errors[#errors + 1] = trade_id .. ": " .. tostring(result)
			end
		end
	end
	return { retried = #trade_ids, completed = completed, errors = errors }
end

function Engine:load_journals()
	local keys = self.storage:keys("trade:") or {}
	local loaded = 0
	local canceled = 0
	local pending = 0
	local errors = {}
	for _, key in ipairs(keys) do
		local trade_id = string.sub(key, #("trade:") + 1)
		local raw = self.storage:get(key)
		local trade, decode_error = self.codec.decode(raw)
		if type(trade) ~= "table" or trade.id ~= trade_id then
			errors[#errors + 1] = key .. ": invalid journal (" .. tostring(decode_error) .. ")"
		elseif self.trades[trade_id] then
			-- The journal is already loaded in this process.
		else
			self:_index_trade(trade)
			loaded = loaded + 1
			if trade.state == "committing" then
				self.pending_commits[trade_id] = true
				pending = pending + 1
			else
				local result = self:cancel(trade_id, "restart_cleanup")
				if result and result.ok then
					canceled = canceled + 1
				else
					errors[#errors + 1] = trade_id .. ": restart cleanup failed"
				end
			end
		end
	end
	return { loaded = loaded, canceled = canceled, pending = pending, errors = errors }
end

function Engine:recover()
	local keys = self.storage:keys("trade:") or {}
	local loaded = 0
	local committed = 0
	local canceled = 0
	local errors = {}
	for _, key in ipairs(keys) do
		local trade_id = string.sub(key, #("trade:") + 1)
		local raw = self.storage:get(key)
		local trade, decode_error = self.codec.decode(raw)
		if type(trade) ~= "table" or trade.id ~= trade_id then
			errors[#errors + 1] = key .. ": invalid journal (" .. tostring(decode_error) .. ")"
		elseif self.trades[trade_id] then
			-- The current process already owns this journal.
		else
			self:_index_trade(trade)
			loaded = loaded + 1
			if trade.state == "committing" then
				self.pending_commits[trade_id] = true
				local ok, result = pcall(function()
					return self:_finalize(trade)
				end)
				if ok and type(result) == "table" and result.ok then
					self.pending_commits[trade_id] = nil
					committed = committed + 1
				else
					local message = not ok and tostring(result) or tostring(result)
					errors[#errors + 1] = trade_id .. ": recovery commit failed: " .. message
				end
			else
				local ok, result = pcall(function()
					return self:cancel(trade_id, "crash_recovery")
				end)
				if ok and type(result) == "table" and result.ok then
					canceled = canceled + 1
				else
					errors[#errors + 1] = trade_id .. ": recovery cancel failed: " .. tostring(result)
				end
			end
		end
	end
	self.stats.recovered = loaded
	return { loaded = loaded, committed = committed, canceled = canceled, errors = errors }
end

function Engine:is_locked(player_name, list_name, slot_index)
	return self.locks[lock_key(player_name, list_name, slot_index)]
end

function Engine:locked_slot_count()
	local count = 0
	for _ in pairs(self.locks) do
		count = count + 1
	end
	return count
end

function Engine:allow_inventory_action(player_name, action, info)
	info = info or {}
	if action == "move" then
		if self.locks[lock_key(player_name, info.from_list, info.from_index)] then
			return 0
		end
		if self.locks[lock_key(player_name, info.to_list, info.to_index)] then
			return 0
		end
		return info.count
	end
	if action == "take" or action == "put" then
		if self.locks[lock_key(player_name, info.listname, info.index)] then
			return 0
		end
	end
	return nil
end

function Engine:status(trade_id, requester)
	local trade = self.trades[trade_id]
	if not trade then
		return self.completed[trade_id]
	end
	if requester then
		local _, side = self:_side_for_player(trade, requester)
		if not side then
			return nil, "player is not part of this trade"
		end
	end
	return deep_copy({
		id = trade.id,
		state = trade.state,
		expires_at = trade.expires_at,
		players = { trade.sides.A.player, trade.sides.B.player },
		offers = {
			A = trade.sides.A.offered and {
				player = trade.sides.A.player,
				slot = trade.sides.A.slot,
				item = trade.sides.A.item,
				confirmed = trade.sides.A.confirmed,
			} or nil,
			B = trade.sides.B.offered and {
				player = trade.sides.B.player,
				slot = trade.sides.B.slot,
				item = trade.sides.B.item,
				confirmed = trade.sides.B.confirmed,
			} or nil,
		},
	})
end

return Engine
