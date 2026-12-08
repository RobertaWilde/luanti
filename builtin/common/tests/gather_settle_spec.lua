-- Busted wrapper for the gather settlement ledger.
--
-- The production module lives in builtin/game and only touches the engine
-- `core` surface at load time through settings and registration calls. This
-- spec installs a minimal mock `core`, loads the module and the shared
-- helper suite (the same file driven by src/unittest/test_gather_settle.cpp),
-- and runs the zero-loss / 100-player concurrency suite plus the performance
-- smoke benchmark. The relative <= 1.05x gate against the real engine
-- inventory/entity adapters is covered by the engine integration benchmark.

local clock_us = 0
_G.core = {
	settings = {
		get = function()
			return nil
		end,
		get_bool = function()
			return false
		end,
	},
	log = function(level, message)
		if os.getenv and os.getenv("GATHER_SETTLE_VERBOSE") == "1" then
			print("[" .. tostring(level) .. "] " .. tostring(message))
		end
	end,
	get_us_time = function()
		return clock_us
	end,
	register_globalstep = function() end,
	register_on_leaveplayer = function() end,
}

-- The benchmark helper samples core.get_us_time itself; give it a real
-- monotonic-ish clock for timing instead of the frozen test clock.
_G.core.get_us_time = function()
	return math.floor(os.clock() * 1000000)
end

dofile("builtin/game/gather_settle.lua")
dofile("builtin/game/tests/test_gather_settle.lua")

describe("core.gather_settle", function()
	it("passes functional, edge-case and 100-player stress tests with zero loss", function()
		assert.is_true(core.__helper_test_gather_settle())
	end)

	it("runs the 10k-settlement performance benchmark within budget", function()
		local elapsed_us = core.__helper_bench_gather_settle()
		assert.is_number(elapsed_us)
		assert.is_true(elapsed_us > 0)
		assert.is_true(elapsed_us < 2000000,
			("benchmark took %.0f us, expected under 2 s"):format(elapsed_us))
	end)
end)
