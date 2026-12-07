-- Tests for the pickup concurrency arbiter (core.pickup_arbiter).
-- Loaded by src/unittest/test_pickup_arbiter.cpp after builtin.

local arbiter = core.pickup_arbiter

local real_get_us_time = core.get_us_time

-- Run fn with a controllable clock, then restore the real one.
local function with_fake_time(fn)
	local fake_now = 0
	core.get_us_time = function()
		return fake_now
	end
	local ok, err = pcall(fn, function(us)
		fake_now = fake_now + us
	end)
	core.get_us_time = real_get_us_time
	if not ok then
		error(err, 2)
	end
end

local function has_record(action, player)
	for _, rec in ipairs(arbiter.get_records()) do
		if rec.action == action and (player == nil or rec.player == player) then
			return true
		end
	end
	return false
end

local tests = {}

-- Basic contention: only one of two players may win the same item.
function tests.test_exclusive_claim()
	arbiter.reset()
	local ok = arbiter.acquire(1, "p1")
	assert(ok, "first acquire must succeed")
	local ok2, why = arbiter.acquire(1, "p2")
	assert(not ok2 and why == "claimed", "second acquire must be denied")
	-- Loser must not be able to commit anything.
	assert(not arbiter.commit(1, "p2"), "loser commit must be rejected")
	assert(arbiter.commit(1, "p1"), "winner commit must succeed")
	assert(arbiter.get_claim(1) == nil, "claim must be gone after commit")
	assert(has_record("acquire", "p1"))
	assert(has_record("deny", "p2"))
	assert(has_record("commit", "p1"))
	assert(has_record("commit_rejected", "p2"))
end

-- Edge case: same player picks up repeatedly.
function tests.test_same_player_repickup()
	arbiter.reset()
	assert(arbiter.acquire(2, "p1"))
	local ok, why = arbiter.acquire(2, "p1")
	assert(ok and why == "already_owned",
		"repeated pickup by the same player must be idempotent")
	assert(arbiter.commit(2, "p1"))
	-- After commit the item id is free again.
	assert(arbiter.acquire(2, "p1"))
	assert(arbiter.commit(2, "p1"))
	assert(has_record("reacquire", "p1"))
end

-- Edge case: occupier disconnects while holding a claim.
function tests.test_owner_disconnect()
	arbiter.reset()
	assert(arbiter.acquire(3, "p1"))
	arbiter.release_player("p1")
	assert(arbiter.get_claim(3) == nil, "disconnect must free the claim")
	local ok = arbiter.acquire(3, "p2")
	assert(ok, "item must be pickable after the occupier left")
	assert(arbiter.commit(3, "p2"))
	assert(has_record("owner_disconnect", "p1"))
end

-- Edge case: item is destroyed while claimed.
function tests.test_item_destroyed()
	arbiter.reset()
	assert(arbiter.acquire(4, "p1"))
	assert(arbiter.release(4, "ttl_expired"), "destroyed item must release its claim")
	assert(arbiter.get_claim(4) == nil)
	-- Late commit/rollback by the former occupier must fail.
	assert(not arbiter.commit(4, "p1"))
	assert(not arbiter.rollback(4, "p1"))
	assert(has_record("release", "p1"))
end

-- Edge case: claim times out (lazy takeover and periodic sweep).
function tests.test_claim_timeout()
	arbiter.reset()
	with_fake_time(function(advance)
		assert(arbiter.acquire(5, "p1"))
		advance(6 * 1e6) -- beyond the 5 s default timeout
		-- Lazy path: another player takes over the expired claim.
		local ok = arbiter.acquire(5, "p2")
		assert(ok, "expired claim must be takeable")
		assert(arbiter.commit(5, "p2"))

		-- Sweep path: a stale claim is expired by the periodic sweep.
		assert(arbiter.acquire(6, "p1"))
		advance(6 * 1e6)
		arbiter.sweep()
		assert(arbiter.get_claim(6) == nil, "sweep must expire stale claims")
		assert(arbiter.acquire(6, "p2"))
		assert(arbiter.rollback(6, "p2"))
	end)
	assert(has_record("expire"))
	assert(has_record("rollback", "p2"))
end

-- Failed pickup rolls back and frees the item for others.
function tests.test_rollback_frees_item()
	arbiter.reset()
	assert(arbiter.acquire(7, "p1"))
	assert(arbiter.rollback(7, "p1"))
	assert(arbiter.get_claim(7) == nil)
	assert(arbiter.acquire(7, "p2"))
	assert(arbiter.commit(7, "p2"))
end

function core.__helper_test_pickup_arbiter()
	for name, fn in pairs(tests) do
		local ok, err = pcall(fn)
		if not ok then
			core.log("error", "pickup arbiter test " .. name .. " failed: " ..
				tostring(err))
			return false
		end
	end
	arbiter.reset()
	return true
end

-- Simulates 1000 concurrent pickups (winner + contending loser each) and
-- returns the total arbitration overhead in microseconds.
function core.__helper_bench_pickup_arbiter()
	arbiter.reset()
	local t0 = real_get_us_time()
	for i = 1, 1000 do
		local id = 100000 + i
		arbiter.acquire(id, "winner")
		local ok = arbiter.acquire(id, "loser")
		assert(not ok, "concurrent pickup must be denied")
		arbiter.commit(id, "winner")
	end
	local elapsed = real_get_us_time() - t0
	arbiter.reset()
	return elapsed
end
