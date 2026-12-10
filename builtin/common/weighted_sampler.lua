local WeightedSampler = {}
WeightedSampler.__index = WeightedSampler

WeightedSampler.HARD_MAX_ENTRIES = 100000
WeightedSampler.DEFAULT_MAX_ENTRIES = 4096
WeightedSampler.DEFAULT_MAX_WEIGHT = 1e20

local function finite_number(value)
	return type(value) == "number"
		and value == value
		and value ~= math.huge
		and value ~= -math.huge
end

local function normalize_config(options)
	options = options or {}
	if type(options) ~= "table" then
		return nil, "InvalidConfig", "options must be a table"
	end

	local max_entries = options.max_entries or WeightedSampler.DEFAULT_MAX_ENTRIES
	if type(max_entries) ~= "number" or max_entries < 1
			or max_entries ~= math.floor(max_entries)
			or max_entries > WeightedSampler.HARD_MAX_ENTRIES then
		return nil, "InvalidConfig", "max_entries is outside the hard cap"
	end

	local max_weight = options.max_weight or WeightedSampler.DEFAULT_MAX_WEIGHT
	if not finite_number(max_weight) or max_weight <= 0 then
		return nil, "InvalidConfig", "max_weight must be a finite positive number"
	end

	return {
		max_entries = max_entries,
		max_weight = max_weight,
	}
end

local function build_alias_table(q, count, slots)
	local small = {}
	local large = {}

	for index = 1, count do
		slots.accept[index] = 0
		slots.alias[index] = index
		if q[index] < 1 then
			small[#small + 1] = index
		else
			large[#large + 1] = index
		end
	end

	while #small > 0 and #large > 0 do
		local small_index = table.remove(small)
		local large_index = table.remove(large)

		slots.accept[small_index] = q[small_index]
		slots.alias[small_index] = large_index

		q[large_index] = q[large_index] + q[small_index] - 1
		if q[large_index] < 0 then
			q[large_index] = 0
		end
		if q[large_index] < 1 then
			small[#small + 1] = large_index
		else
			large[#large + 1] = large_index
		end
	end

	for _, index in ipairs(small) do
		slots.accept[index] = math.max(0, q[index])
		slots.alias[index] = index
	end
	for _, index in ipairs(large) do
		slots.accept[index] = 1
		slots.alias[index] = index
	end
end

function WeightedSampler.new(weights, options)
	if type(weights) ~= "table" then
		return nil, "InvalidWeightTable", "weights must be an array-like table"
	end

	local config, error_code, message = normalize_config(options)
	if not config then
		return nil, error_code, message
	end

	local count = #weights
	if count == 0 then
		return nil, "EmptyTable", "weight table is empty"
	end
	if count > config.max_entries then
		return nil, "EntryLimitExceeded",
				"entry count exceeds max_entries hard cap"
	end

	local maximum = 0
	for index = 1, count do
		local weight = weights[index]
		if type(weight) ~= "number" then
			return nil, "InvalidWeight", index
		end
		if not finite_number(weight) then
			return nil, "NonFiniteWeight", index
		end
		if weight < 0 then
			return nil, "NegativeWeight", index
		end
		if weight > config.max_weight then
			return nil, "WeightTooLarge", index
		end
		if weight > maximum then
			maximum = weight
		end
	end

	if maximum == 0 then
		return nil, "NoPositiveWeight", "at least one weight must be positive"
	end

	local scaled = {}
	local sum = 0
	local compensation = 0
	for index = 1, count do
		scaled[index] = weights[index] / maximum
		local adjusted = scaled[index] - compensation
		local next_sum = sum + adjusted
		compensation = (next_sum - sum) - adjusted
		sum = next_sum
	end

	for index = 1, count do
		scaled[index] = scaled[index] / sum * count
	end

	local slots = {
		accept = {},
		alias = {},
	}
	build_alias_table(scaled, count, slots)

	return setmetatable({
		count = count,
		accept = slots.accept,
		alias = slots.alias,
		config = config,
	}, WeightedSampler)
end

function WeightedSampler.for_entries(entries, weight_key, options)
	if type(entries) ~= "table" then
		return nil, "InvalidEntryTable", "entries must be an array-like table"
	end

	weight_key = weight_key or "weight"
	local weights = {}
	for index, entry in ipairs(entries) do
		if type(entry) ~= "table" then
			return nil, "InvalidEntry", index
		end
		weights[index] = entry[weight_key]
	end

	local sampler, error_code, message = WeightedSampler.new(weights, options)
	if not sampler then
		return nil, error_code, message
	end
	return sampler, weights
end

function WeightedSampler:sample(rng)
	local random = rng or math.random
	if type(random) ~= "function" then
		return nil, "InvalidRng"
	end

	local first = random()
	if not finite_number(first) or first < 0 or first >= 1 then
		return nil, "InvalidRandom"
	end

	local slot = math.floor(first * self.count) + 1
	if slot < 1 then
		slot = 1
	elseif slot > self.count then
		slot = self.count
	end

	local threshold = self.accept[slot]
	if threshold <= 0 then
		return self.alias[slot]
	end
	if threshold >= 1 then
		return slot
	end

	local threshold_random = random()
	if not finite_number(threshold_random)
			or threshold_random < 0 or threshold_random >= 1 then
		return nil, "InvalidRandom"
	end

	if threshold_random < threshold then
		return slot
	end
	return self.alias[slot]
end

function WeightedSampler:size()
	return self.count
end

local HotWeightedTable = {}
HotWeightedTable.__index = HotWeightedTable

function WeightedSampler.hot(weights, options)
	local sampler, error_code, message = WeightedSampler.new(weights, options)
	if not sampler then
		return nil, error_code, message
	end
	return setmetatable({
		current = sampler,
		updates = 0,
		rejections = 0,
		last_error = "Ok",
	}, HotWeightedTable)
end

function HotWeightedTable:update(weights, options)
	local next_sampler, error_code, message = WeightedSampler.new(weights, options)
	if not next_sampler then
		self.rejections = self.rejections + 1
		self.last_error = error_code
		return false, error_code, message
	end
	self.current = next_sampler
	self.updates = self.updates + 1
	self.last_error = "Ok"
	return true
end

function HotWeightedTable:sample(rng)
	return self.current:sample(rng)
end

function HotWeightedTable:snapshot()
	return self.current
end

local Registry = {}
Registry.__index = Registry

function WeightedSampler.registry(options)
	options = options or {}
	local max_tables = options.max_tables or 64
	if type(max_tables) ~= "number" or max_tables < 1
			or max_tables ~= math.floor(max_tables) or max_tables > 10000 then
		return nil, "InvalidConfig"
	end
	return setmetatable({
		tables = {},
		count = 0,
		max_tables = max_tables,
		max_key_length = options.max_key_length or 128,
	}, Registry)
end

function Registry:publish(key, weights, options)
	if type(key) ~= "string" or key == "" or #key > self.max_key_length then
		return false, "InvalidKey"
	end

	local existing = self.tables[key]
	if existing then
		return existing:update(weights, options)
	end

	if self.count >= self.max_tables then
		return false, "CapacityExceeded"
	end

	local table, error_code, message = WeightedSampler.hot(weights, options)
	if not table then
		return false, error_code, message
	end
	self.tables[key] = table
	self.count = self.count + 1
	return true
end

function Registry:get(key)
	return self.tables[key]
end

function Registry:size()
	return self.count
end

function Registry:erase(key)
	if not self.tables[key] then
		return false
	end
	self.tables[key] = nil
	self.count = self.count - 1
	return true
end

return WeightedSampler
