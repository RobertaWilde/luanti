-- Safe gathering settlement ledger.
--
-- A max-speed mining burst can finish the exact node that fills the last
-- free inventory slot. A naive settlement then has nowhere to put the
-- resulting material and may skip it without any trace. This module routes
-- every gathered unit through one settlement that guarantees:
--
--   * no item is ever silently lost: whatever the inventory cannot accept
--     is preserved as a tracked overflow drop or queued for retry, so the
--     reconciled "lost" count is always 0;
--   * every settlement and every overflow is written to an audit ring and
--     to the engine log when material spills;
--   * a per-player / per-item ledger keeps monotonic, non-negative counters
--     and an idempotency key, so retries and a 100-player burst can never
--     produce negative counts or duplicate accounting.
--
-- Ledger table layout ("player - item - accumulated counts - status"):
--   accounts[player][item] = {
--       player, item,
--       requested   = <total units requested>,
--       stored      = <total units accepted by the inventory>,
--       overflow    = <total units preserved as spawned drops>,
--       pending     = <units waiting for capacity / spawn retry>,
--       settlements = <number of settlements>,
--       last_seq    = <sequence of the latest settlement>,
--       status      = "empty" | "stored" | "overflowing" | "pending",
--   }
--
-- The core ledger (`core.gather_settle.new`) is engine-independent: clock,
-- logging and the inventory / overflow adapters are injected, which keeps
-- it testable under the engine unittest runner and under plain Lua.

core.gather_settle = {}
local GS = core.gather_settle

-- Cache engine entry points on the hot path (the module is loaded after the
-- core API exists; test harnesses install their mocks before dofile).
local core_get_us_time = core.get_us_time
local core_log = core.log

local RECORDS_MAX_DEFAULT = 2048
local DEDUP_MAX_DEFAULT = 8192
local FLUSH_INTERVAL_DEFAULT = 0.5

-- Normalize a count coming from Lua/engine/mock code: never let a negative
-- or non-integer value reach the ledger.
local function clamp_count(value)
	local n = math.floor(tonumber(value) or 0)
	if n < 0 then
		return 0
	end
	return n
end

local function zero_stats()
	return {
		settlements = 0,
		duplicates = 0,
		rejected = 0,
		units_requested = 0,
		units_stored = 0,
		units_overflow = 0,
		units_pending = 0,
		lost = 0,
	}
end

local Ledger = {}
Ledger.__index = Ledger
GS.Ledger = Ledger

-- Create an independent ledger. `config` may override:
--   records_max  (ring buffer capacity, default 2048)
--   dedup_max    (idempotency cache capacity, default 8192)
--   policy       "drop" (spawn leftovers, default) or "queue" (hold and retry)
--   log_events   (emit engine log lines for overflow, default true)
--   get_time     (returns microseconds; defaults to core.get_us_time)
--   log          (level, message) logger; defaults to core.log
function GS.new(config)
	config = config or {}
	local self = setmetatable({}, Ledger)

	self.records_max = math.max(16, tonumber(config.records_max) or RECORDS_MAX_DEFAULT)
	self.dedup_max = math.max(16, tonumber(config.dedup_max) or DEDUP_MAX_DEFAULT)
	self.policy = config.policy == "queue" and "queue" or "drop"
	self.log_events = config.log_events ~= false
	self.get_time = config.get_time or function()
		if core_get_us_time then
			return core_get_us_time()
		end
		return math.floor(os.clock() * 1e6)
	end
	self.log = config.log or function(level, message)
		if core_log then
			core_log(level, message)
		end
	end

	self.accounts = {}
	self.pending = {}
	self.requests = {}
	self.dedup_queue = {}
	self.dedup_head = 1
	self.dedup_count = 0

	-- Circular ring of reusable record tables (no per-event allocation
	-- after the ring is warm, which keeps the hot path near raw cost).
	self.records = {}
	self.record_next = 1
	self.record_count = 0

	self.stats = zero_stats()
	self.seq = 0
	return self
end

-- Get (or create) the per-player / per-item account row.
function Ledger:account(player, item)
	local by_player = self.accounts[player]
	if not by_player then
		by_player = {}
		self.accounts[player] = by_player
	end
	local row = by_player[item]
	if not row then
		row = {
			player = player,
			item = item,
			requested = 0,
			stored = 0,
			overflow = 0,
			pending = 0,
			settlements = 0,
			last_seq = 0,
			status = "empty",
		}
		by_player[item] = row
	end
	return row
end

-- Append one audit record, reusing the ring slot's table.
function Ledger:write_record(fields)
	local index = self.record_next
	local record = self.records[index]
	if not record then
		record = {}
		self.records[index] = record
	end
	record.seq = fields.seq
	record.time = fields.time
	record.player = fields.player
	record.item = fields.item
	record.request_id = fields.request_id
	record.action = fields.action
	record.requested = fields.requested or 0
	record.stored = fields.stored or 0
	record.overflow = fields.overflow or 0
	record.pending = fields.pending or 0
	record.duplicate = fields.duplicate == true
	record.detail = fields.detail

	self.record_next = index % self.records_max + 1
	if self.record_count < self.records_max then
		self.record_count = self.record_count + 1
	end
	return record
end

-- Audit records in chronological order (oldest first).
function Ledger:get_records()
	local out = {}
	for i = 1, self.record_count do
		out[i] = self.records[(self.record_next - i - 1) % self.records_max + 1]
	end
	local count = #out
	for i = 1, math.floor(count / 2) do
		out[i], out[count - i + 1] = out[count - i + 1], out[i]
	end
	return out
end

function Ledger:get_record_count()
	return self.record_count
end

-- Remember a settled request id for idempotent replay, with bounded FIFO
-- eviction so long-running servers do not grow the cache forever.
function Ledger:store_request(request_id, result)
	if request_id == nil or self.requests[request_id] ~= nil then
		return
	end
	local slot = self.dedup_head
	if self.dedup_count == self.dedup_max then
		local oldest = self.dedup_queue[slot]
		if oldest ~= nil then
			self.requests[oldest] = nil
		end
	end
	self.dedup_queue[slot] = request_id
	self.requests[request_id] = result
	self.dedup_head = slot % self.dedup_max + 1
	if self.dedup_count < self.dedup_max then
		self.dedup_count = self.dedup_count + 1
	end
end

local function make_result(ok, fields)
	local result = {
		ok = ok,
		duplicate = false,
		request_id = fields.request_id,
		reason = fields.reason,
		requested = fields.requested or 0,
		stored = fields.stored or 0,
		overflow = fields.overflow or 0,
		pending = fields.pending or 0,
		lost = 0,
	}
	return result
end

-- Settle one gathering batch atomically.
--
-- `req` fields:
--   player             player name (string; non-empty)
--   item               item name (string; non-empty)
--   amount             requested unit count (positive number)
--   request_id         optional idempotency key; a replayed key returns the
--                      original outcome and counts nothing again
--   add_to_inventory   function(item, count) -> accepted_count
--                      (engine glue binds this to InvRef:add_item)
--   spawn_overflow     function(item, count) -> preserved_count
--                      (engine glue binds this to core.add_item)
--
-- All state mutation happens after the adapter calls return using their
-- authoritative counts; the critical section contains no yield, so the
-- single-threaded Lua server interleaving of 100 players cannot corrupt it.
function Ledger:settle(req)
	req = req or {}
	local player = tostring(req.player or "")
	local item = tostring(req.item or "")
	local amount = clamp_count(req.amount)
	local request_id = req.request_id

	self.seq = self.seq + 1
	local seq = self.seq
	local now = self:get_time()

	-- Idempotent replay: return the cached outcome without touching counters.
	if request_id ~= nil and self.requests[request_id] ~= nil then
		local cached = self.requests[request_id]
		self.stats.duplicates = self.stats.duplicates + 1
		self:write_record({
			seq = seq, time = now, player = player, item = item,
			request_id = request_id, action = "duplicate",
			requested = cached.requested, stored = cached.stored,
			overflow = cached.overflow, pending = cached.pending,
			duplicate = true, detail = "idempotent_replay",
		})
		local replay_result = make_result(true, {
			request_id = request_id, requested = cached.requested,
			stored = cached.stored, overflow = cached.overflow,
			pending = cached.pending,
		})
		replay_result.duplicate = true
		return replay_result
	end

	if player == "" or item == "" or amount <= 0 then
		self.stats.rejected = self.stats.rejected + 1
		local reason = player == "" and "missing_player"
			or (item == "" and "missing_item" or "bad_amount")
		self:write_record({
			seq = seq, time = now, player = player, item = item,
			request_id = request_id, action = "rejected",
			requested = amount, detail = reason,
		})
		return make_result(false, {
			request_id = request_id, reason = reason, requested = amount,
		})
	end

	local row = self:account(player, item)
	row.settlements = row.settlements + 1
	row.last_seq = seq
	row.requested = row.requested + amount
	self.stats.settlements = self.stats.settlements + 1
	self.stats.units_requested = self.stats.units_requested + amount

	-- 1) Accept into the inventory. The adapter reports the authoritative
	--    accepted count (derived from the engine's leftover stack).
	local stored = 0
	if type(req.add_to_inventory) == "function" then
		local ok, accepted = pcall(req.add_to_inventory, item, amount)
		if ok and type(accepted) == "number" then
			stored = clamp_count(accepted)
			if stored > amount then
				stored = amount
			end
		end
		-- If the adapter raises, stored stays 0 and the whole batch is
		-- preserved through the overflow path instead of being lost.
	end
	local remainder = amount - stored
	row.stored = row.stored + stored
	self.stats.units_stored = self.stats.units_stored + stored

	-- 2) Preserve the remainder. "drop" spawns tracked entities; anything
	--    that cannot be spawned is queued for flush. "queue" always holds.
	local overflow = 0
	local queued = 0
	if remainder > 0 and self.policy == "drop"
			and type(req.spawn_overflow) == "function" then
		local ok, preserved = pcall(req.spawn_overflow, item, remainder)
		if ok and type(preserved) == "number" then
			overflow = clamp_count(preserved)
			if overflow > remainder then
				overflow = remainder
			end
		end
		queued = remainder - overflow
	elseif remainder > 0 then
		queued = remainder
	end

	if overflow > 0 then
		row.overflow = row.overflow + overflow
		self.stats.units_overflow = self.stats.units_overflow + overflow
	end
	if queued > 0 then
		row.pending = row.pending + queued
		self.stats.units_pending = self.stats.units_pending + queued
		local player_pending = self.pending[player]
		if not player_pending then
			player_pending = {}
			self.pending[player] = player_pending
		end
		player_pending[item] = (player_pending[item] or 0) + queued
	end

	if row.pending > 0 then
		row.status = "pending"
	elseif row.overflow > 0 then
		row.status = "overflowing"
	else
		row.status = "stored"
	end

	local action = (remainder > 0) and "settle_overflow" or "settle"
	self:write_record({
		seq = seq, time = now, player = player, item = item,
		request_id = request_id, action = action,
		requested = amount, stored = stored,
		overflow = overflow, pending = queued,
		detail = self.policy,
	})

	local result = make_result(true, {
		request_id = request_id, requested = amount, stored = stored,
		overflow = overflow, pending = queued,
	})
	self:store_request(request_id, result)
	return result
end

-- Retry all queued units through player-keyed adapters:
--   adapters.add_to_inventory(player, item, count) -> accepted
--   adapters.spawn_overflow(player, item, count)   -> preserved
-- Returns a summary of what moved.
function Ledger:flush(adapters)
	adapters = adapters or {}
	local summary = {stored = 0, overflow = 0, still_pending = 0}

	for player, items in pairs(self.pending) do
		for item, count in pairs(items) do
			local row = self:account(player, item)
			local remaining = count

			if remaining > 0 and type(adapters.add_to_inventory) == "function" then
				local ok, accepted = pcall(adapters.add_to_inventory, player, item, remaining)
				if ok and type(accepted) == "number" then
					accepted = clamp_count(accepted)
					if accepted > remaining then
						accepted = remaining
					end
					if accepted > 0 then
						row.stored = row.stored + accepted
						row.pending = row.pending - accepted
						self.stats.units_stored = self.stats.units_stored + accepted
						self.stats.units_pending = self.stats.units_pending - accepted
						summary.stored = summary.stored + accepted
						remaining = remaining - accepted
						self:write_record({
							seq = self.seq + 1, time = self:get_time(),
							player = player, item = item, action = "flush_store",
							requested = count, stored = accepted,
							pending = count - accepted,
						})
						self.seq = self.seq + 1
					end
				end
			end

			if remaining > 0 and type(adapters.spawn_overflow) == "function" then
				local ok, preserved = pcall(adapters.spawn_overflow, player, item, remaining)
				if ok and type(preserved) == "number" then
					preserved = clamp_count(preserved)
					if preserved > remaining then
						preserved = remaining
					end
					if preserved > 0 then
						row.overflow = row.overflow + preserved
						row.pending = row.pending - preserved
						self.stats.units_overflow = self.stats.units_overflow + preserved
						self.stats.units_pending = self.stats.units_pending - preserved
						summary.overflow = summary.overflow + preserved
						remaining = remaining - preserved
						self:write_record({
							seq = self.seq + 1, time = self:get_time(),
							player = player, item = item, action = "flush_overflow",
							requested = count, overflow = preserved,
							pending = remaining,
						})
						self.seq = self.seq + 1
					end
				end
			end

			if row.pending <= 0 then
				items[item] = nil
			else
				items[item] = row.pending
				summary.still_pending = summary.still_pending + row.pending
			end
		end
		if next(items) == nil then
			self.pending[player] = nil
		end
	end

	return summary
end

-- Scan every account for negative/non-integer counters and conservation:
-- requested == stored + overflow + pending. Returns ok, problems, totals.
function Ledger:check_invariants()
	local problems = {}
	local totals = {requested = 0, stored = 0, overflow = 0, pending = 0}

	local function check_counter(name, value)
		if type(value) ~= "number" or value < 0 or value ~= math.floor(value) then
			problems[#problems + 1] = name .. " has invalid count " .. tostring(value)
		end
	end

	for player, items in pairs(self.accounts) do
		for item, row in pairs(items) do
			local prefix = "account[" .. tostring(player) .. "][" .. tostring(item) .. "]"
			check_counter(prefix .. ".requested", row.requested)
			check_counter(prefix .. ".stored", row.stored)
			check_counter(prefix .. ".overflow", row.overflow)
			check_counter(prefix .. ".pending", row.pending)
			check_counter(prefix .. ".settlements", row.settlements)
			totals.requested = totals.requested + row.requested
			totals.stored = totals.stored + row.stored
			totals.overflow = totals.overflow + row.overflow
			totals.pending = totals.pending + row.pending
			if row.stored + row.overflow + row.pending ~= row.requested then
				problems[#problems + 1] = prefix .. " violates conservation"
			end
			local queued = self.pending[player] and self.pending[player][item] or 0
			if queued ~= row.pending then
				problems[#problems + 1] = prefix .. " pending table drift"
			end
		end
	end

	local stats = self.stats
	check_counter("stats.units_requested", stats.units_requested)
	check_counter("stats.units_stored", stats.units_stored)
	check_counter("stats.units_overflow", stats.units_overflow)
	check_counter("stats.units_pending", stats.units_pending)
	if stats.units_requested ~= stats.units_stored
			+ stats.units_overflow + stats.units_pending then
		problems[#problems + 1] = "stats violate conservation"
	end

	return #problems == 0, problems, totals
end

-- Reconcile the ledger: returns totals plus `lost`, which must be 0 for a
-- correct settlement (every requested unit is stored, spawned or queued).
function Ledger:reconcile()
	local ok, problems, totals = self:check_invariants()
	totals.lost = totals.requested - totals.stored - totals.overflow - totals.pending
	if totals.lost < 0 then
		totals.lost = 0
	end
	totals.ok = ok and totals.lost == 0
	totals.problems = problems
	return totals
end

function Ledger:get_stats()
	return self.stats
end

function Ledger:get_accounts()
	return self.accounts
end

-- Wipe all state (used by tests between cases).
function Ledger:reset()
	self.accounts = {}
	self.pending = {}
	self.requests = {}
	self.dedup_queue = {}
	self.dedup_head = 1
	self.dedup_count = 0
	self.records = {}
	self.record_next = 1
	self.record_count = 0
	self.seq = 0
	self.stats = zero_stats()
end

-- ---------------------------------------------------------------------------
-- Engine-bound default ledger and the real node-dig settlement hook.
-- ---------------------------------------------------------------------------

local policy_setting = core.settings:get("gather_settle_overflow_policy")
local default_policy = policy_setting == "queue" and "queue" or "drop"
local log_setting = core.settings:get("gather_settle_log_events")
local default_log_events = log_setting ~= "false"

local ledger = GS.new({
	policy = default_policy,
	log_events = default_log_events,
})
GS.ledger = ledger
GS.dig_seq = 0

-- Count-based adapter over a real player InventoryRef. Chunks by the item's
-- stack max so oversized batches never exceed one stack.
local function inventory_adapter(inv)
	return function(item_name, count)
		local accepted_total = 0
		local remaining = clamp_count(count)
		local max_stack = ItemStack(item_name):get_stack_max()
		if not max_stack or max_stack <= 0 then
			max_stack = 99
		end
		while remaining > 0 do
			local chunk = math.min(remaining, max_stack)
			local stack = ItemStack({name = item_name, count = chunk})
			local left = inv:add_item("main", stack)
			local left_count = 0
			if left and not left:is_empty() then
				left_count = clamp_count(left:get_count())
			end
			local accepted = chunk - math.min(left_count, chunk)
			accepted_total = accepted_total + accepted
			remaining = remaining - accepted
			if accepted <= 0 then
				break -- inventory is full; the rest goes to overflow
			end
		end
		return accepted_total
	end
end

-- Count-based adapter over core.add_item, scattering leftovers around the
-- settlement position exactly like the historical node-drop behavior.
local function spawn_adapter(pos)
	return function(item_name, count)
		local preserved_total = 0
		local remaining = clamp_count(count)
		local max_stack = ItemStack(item_name):get_stack_max()
		if not max_stack or max_stack <= 0 then
			max_stack = 99
		end
		while remaining > 0 do
			local chunk = math.min(remaining, max_stack)
			local drop_pos = vector.offset(pos,
				math.random() / 2 - 0.25,
				math.random() / 2 - 0.25,
				math.random() / 2 - 0.25)
			local obj = core.add_item(drop_pos,
				ItemStack({name = item_name, count = chunk}))
			if obj == nil then
				break -- spawn failed; the ledger queues these units for retry
			end
			preserved_total = preserved_total + chunk
			remaining = remaining - chunk
		end
		return preserved_total
	end
end

-- Throttled engine-log reporter. The per-settlement audit ring always keeps
-- the complete record; the server log receives the first overflow of a
-- burst immediately and at most one aggregate line per second, so a
-- max-speed full-bag burst can neither make logging part of the hot path
-- nor flood the log.
local LOG_SUMMARY_INTERVAL_US = 1000000
local report = {
	window_start = 0,
	overflow_events = 0,
	overflow_units = 0,
	last_actor = nil,
	last_item = nil,
	last_count = 0,
	last_pos = nil,
	pending_events = 0,
	pending_units = 0,
	pending_reported = false,
}

local function log_now(level, message)
	if ledger.log_events then
		ledger.log(level, message)
	end
end

local function report_settlement(result, info)
	if not ledger.log_events then
		return
	end
	local now = core_get_us_time()
	if result.overflow > 0 then
		if report.overflow_events == 0 then
			report.window_start = now
			log_now("action", string.format(
				"[gather_settle] %s inventory full: %d x %s overflowed "
					.. "to drops at %s (request %s)",
				info.actor, result.overflow, info.item,
				core.pos_to_string(info.pos), info.request_id))
		end
		report.overflow_events = report.overflow_events + 1
		report.overflow_units = report.overflow_units + result.overflow
		report.last_actor = info.actor
		report.last_item = info.item
		report.last_count = result.overflow
		report.last_pos = info.pos
	end
	if result.pending > 0 then
		if not report.pending_reported then
			report.pending_reported = true
			log_now("warning", string.format(
				"[gather_settle] %d x %s could not be stored or spawned "
					.. "for %s; queued for retry (request %s)",
				result.pending, info.item, info.actor, info.request_id))
		end
		report.pending_events = report.pending_events + 1
		report.pending_units = report.pending_units + result.pending
	end
end

-- Emit the aggregate summary once the reporting window elapsed; the
-- periodic globalstep calls this, and `force` flushes immediately.
function GS.flush_log_summary(force)
	local now = core_get_us_time()
	if report.overflow_events > 0
			and (force or now - report.window_start >= LOG_SUMMARY_INTERVAL_US) then
		log_now("action", string.format(
			"[gather_settle] overflow burst summary: %d settlement(s), "
				.. "%d unit(s) preserved as drops; last: %d x %s for %s at %s",
			report.overflow_events, report.overflow_units,
			report.last_count, tostring(report.last_item),
			tostring(report.last_actor),
			core.pos_to_string(report.last_pos or {x = 0, y = 0, z = 0})))
		report.overflow_events = 0
		report.overflow_units = 0
	end
	if report.pending_events > 0
			and (force or now - report.window_start >= LOG_SUMMARY_INTERVAL_US) then
		log_now("warning", string.format(
			"[gather_settle] retry queue summary: %d settlement(s), "
				.. "%d unit(s) waiting for capacity/spawn",
			report.pending_events, report.pending_units))
		report.pending_events = 0
		report.pending_units = 0
		report.pending_reported = false
	end
end

-- Settle the drops of one dug node through the guarded ledger. This is the
-- replacement body of core.handle_node_drops (see builtin/game/item.lua).
function GS.settle_node_drops(pos, drops, digger)
	if type(drops) ~= "table" then
		return
	end

	local player_name = ""
	local inv = nil
	if digger and digger.is_player and digger:is_player() then
		player_name = digger:get_player_name() or ""
		inv = digger:get_inventory()
	end

	local actor = player_name ~= "" and player_name
		or ("nonplayer:" .. tostring(digger))
	local base_pos = pos or {x = 0, y = 0, z = 0}
	-- Non-player diggers have no inventory: use the generic count adapters
	-- (this path is not part of the player gathering hot path).
	local generic_spawn = spawn_adapter(base_pos)

	for _, dropped in pairs(drops) do
		local stack = ItemStack(dropped)
		if not stack:is_empty() then
			GS.dig_seq = GS.dig_seq + 1
			local request_id = "node-dig-" .. GS.dig_seq
			local amount = stack:get_count()

			-- Lean hot path: reuse the real ItemStacks exactly like the
			-- historical handle_node_drops body, so the only added cost is
			-- the O(1) ledger settlement itself.
			local leftover_stack
			local add_to_inventory
			local spawn_overflow
			if inv then
				add_to_inventory = function()
					local left = inv:add_item("main", stack)
					if left and not left:is_empty() then
						leftover_stack = left
						return amount - math.min(left:get_count(), amount)
					end
					leftover_stack = nil
					return amount
				end
				spawn_overflow = function(_item_name, count)
					-- The engine's own leftover stack is the exact remainder.
					if leftover_stack and leftover_stack:get_count() == count then
						local drop_pos = vector.offset(base_pos,
							math.random() / 2 - 0.25,
							math.random() / 2 - 0.25,
							math.random() / 2 - 0.25)
						local obj = core.add_item(drop_pos, leftover_stack)
						return obj ~= nil and count or 0
					end
					return generic_spawn(_item_name, count)
				end
			else
				spawn_overflow = generic_spawn
			end

			local result = ledger:settle({
				player = actor,
				item = stack:get_name(),
				amount = amount,
				request_id = request_id,
				add_to_inventory = add_to_inventory,
				spawn_overflow = spawn_overflow,
			})

			report_settlement(result, {
				actor = actor,
				item = stack:get_name(),
				pos = base_pos,
				request_id = request_id,
			})
		end
	end
end

-- Retry queued overflow for online players using their current inventory
-- and position. Called periodically by the globalstep below.
function GS.flush_pending()
	return ledger:flush({
		add_to_inventory = function(player, item, count)
			local player_obj = core.get_player_by_name(player)
			local inv = player_obj and player_obj:get_inventory()
			if not inv then
				return 0
			end
			return inventory_adapter(inv)(item, count)
		end,
		spawn_overflow = function(player, item, count)
			local player_obj = core.get_player_by_name(player)
			local pos = player_obj and player_obj:get_pos()
			if not pos then
				pos = {x = 0, y = 0, z = 0}
			end
			return spawn_adapter(pos)(item, count)
		end,
	})
end

-- Convenience wrappers for mods and tooling.
function GS.settle(req)
	return ledger:settle(req)
end

function GS.get_stats()
	return ledger:get_stats()
end

function GS.get_records()
	return ledger:get_records()
end

function GS.reconcile()
	return ledger:reconcile()
end

local flush_timer = 0
core.register_globalstep(function(dtime)
	flush_timer = flush_timer + dtime
	if flush_timer >= FLUSH_INTERVAL_DEFAULT then
		flush_timer = 0
		GS.flush_pending()
		GS.flush_log_summary()
	end
end)

core.register_on_leaveplayer(function(player)
	-- Give a disconnected player's queued units a chance to become drops at
	-- their last position; anything still pending remains auditable.
	local name = player:get_player_name()
	if ledger.pending[name] then
		GS.flush_pending()
	end
end)

return GS
