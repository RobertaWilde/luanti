local WeightedSampler = dofile("builtin/common/weighted_sampler.lua")

local function make_rng(seed)
	local state = seed
	return function()
		state = (state * 16807) % 2147483647
		return state / 2147483647
	end
end

local function count_samples(sampler, iterations, seed)
	local rng = make_rng(seed)
	local counts = {}
	for index = 1, sampler:size() do
		counts[index] = 0
	end
	for _ = 1, iterations do
		local index = assert(sampler:sample(rng))
		counts[index] = counts[index] + 1
	end
	return counts
end

describe("weighted_sampler", function()
	it("matches uniform weights", function()
		local sampler = assert(WeightedSampler.new({1, 1, 1, 1}))
		local counts = count_samples(sampler, 400000, 7665601)
		for index = 1, 4 do
			assert.is_true(counts[index] > 95000 and counts[index] < 105000)
		end
	end)

	it("matches extremely skewed weights", function()
		local sampler = assert(WeightedSampler.new({1, 1, 998}))
		local counts = count_samples(sampler, 1000000, 7665602)
		assert.is_true(counts[1] > 700 and counts[1] < 1300)
		assert.is_true(counts[2] > 700 and counts[2] < 1300)
		assert.is_true(counts[3] > 997000)
	end)

	it("never selects zero-weight entries", function()
		local sampler = assert(WeightedSampler.new({0, 2, 0, 8, 0}))
		local counts = count_samples(sampler, 500000, 7665603)
		assert.equal(0, counts[1])
		assert.equal(0, counts[3])
		assert.equal(0, counts[5])
		assert.is_true(counts[2] > 95000 and counts[2] < 105000)
		assert.is_true(counts[4] > 395000 and counts[4] < 405000)
	end)

	it("keeps zero entries out of a large alias table", function()
		local weights = {}
		for index = 1, 32 do
			if index % 2 == 0 then
				weights[index] = index
			else
				weights[index] = 0
			end
		end
		local sampler = assert(WeightedSampler.new(weights))
		local counts = count_samples(sampler, 300000, 76656031)
		for index = 1, 32, 2 do
			assert.equal(0, counts[index])
		end
		assert.is_true(counts[2] > 1500 and counts[2] < 3000)
	end)

	it("handles overflowing raw sums by ratio scaling", function()
		local huge = 2^64 - 1
		local sampler = assert(WeightedSampler.new({huge, huge}, {
			max_weight = 2^64,
		}))
		local counts = count_samples(sampler, 400000, 7665604)
		assert.is_true(counts[1] > 195000 and counts[1] < 205000)
		assert.is_true(counts[2] > 195000 and counts[2] < 205000)
	end)

	it("rejects invalid tables observably", function()
		local sampler, error_code = WeightedSampler.new({})
		assert.is_nil(sampler)
		assert.equal("EmptyTable", error_code)

		sampler, error_code = WeightedSampler.new({0, 0})
		assert.is_nil(sampler)
		assert.equal("NoPositiveWeight", error_code)

		sampler, error_code = WeightedSampler.new({1, -2})
		assert.is_nil(sampler)
		assert.equal("NegativeWeight", error_code)

		sampler, error_code = WeightedSampler.new({1, 0 / 0})
		assert.is_nil(sampler)
		assert.equal("NonFiniteWeight", error_code)

		sampler, error_code = WeightedSampler.new({1, math.huge})
		assert.is_nil(sampler)
		assert.equal("NonFiniteWeight", error_code)

		sampler, error_code = WeightedSampler.new({1, 1e100})
		assert.is_nil(sampler)
		assert.equal("WeightTooLarge", error_code)

		sampler, error_code = WeightedSampler.new({1, 2, 3}, {
			max_entries = 2,
		})
		assert.is_nil(sampler)
		assert.equal("EntryLimitExceeded", error_code)
	end)

	it("isolates snapshots from later caller mutation", function()
		local weights = {1, 2, 3, 4}
		local sampler = assert(WeightedSampler.new(weights))
		weights[1] = -1
		weights[2] = math.huge
		weights[3] = 1e100
		weights[4] = 0
		local rng = make_rng(7665605)
		for _ = 1, 10000 do
			local index = assert(sampler:sample(rng))
			assert.is_true(index >= 1 and index <= 4)
		end
	end)

	it("keeps the last good table after a rejected hot update", function()
		local hot = assert(WeightedSampler.hot({1, 1, 1, 1}))
		local accepted, error_code = hot:update({1, -1})
		assert.is_false(accepted)
		assert.equal("NegativeWeight", error_code)
		assert.equal(1, hot.rejections)
		assert.equal("NegativeWeight", hot.last_error)
		assert.equal(4, hot:snapshot():size())

		assert.is_true(hot:update({0, 1, 0, 3}))
		assert.equal(1, hot.updates)
		local counts = count_samples(hot:snapshot(), 200000, 7665606)
		assert.equal(0, counts[1])
		assert.equal(0, counts[3])
		assert.is_true(counts[2] > 45000 and counts[2] < 55000)
		assert.is_true(counts[4] > 145000 and counts[4] < 155000)
	end)

	it("enforces a bounded registry", function()
		local registry = assert(WeightedSampler.registry({max_tables = 2}))
		assert.is_true(registry:publish("dirt", {1, 1}))
		assert.is_true(registry:publish("stone", {1, 9}))
		local accepted, error_code = registry:publish("ore", {1, 1})
		assert.is_false(accepted)
		assert.equal("CapacityExceeded", error_code)
		assert.equal(2, registry:size())

		local dirt = assert(registry:get("dirt"))
		assert.is_false(dirt:update({1, -1}))
		assert.equal(1, dirt.rejections)
		assert.equal(2, dirt:snapshot():size())

		assert.is_false(registry:publish("", {1}))
		assert.is_true(registry:erase("dirt"))
		assert.equal(1, registry:size())
		assert.is_false(registry:erase("dirt"))
	end)

	it("samples aligned entry objects through for_entries", function()
		local entries = {
			{name = "common", weight = 1},
			{name = "rare", weight = 3},
		}
		local sampler = assert(WeightedSampler.for_entries(entries, "weight"))
		local rng = make_rng(7665607)
		for _ = 1, 1000 do
			local index = assert(sampler:sample(rng))
			assert.is_true(entries[index].name == "common"
					or entries[index].name == "rare")
		end
	end)
end)
