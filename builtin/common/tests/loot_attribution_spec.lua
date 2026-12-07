_G.core = {}
dofile("builtin/common/loot_attribution.lua")

local la = core.loot_attribution

describe("loot_attribution", function()
	it("attributes ownership by damage share", function()
		local t = la.new({decay_half_life = 0, protection_duration = 10})
		t:record_damage("mob1", "alice", 60, 0)
		t:record_damage("mob1", "bob", 40, 0)
		local s = t:settle("mob1", 0)
		assert.equal("alice", s.owner)
		assert.equal(60, s.contributions.alice)
		assert.equal(40, s.contributions.bob)
		assert.equal(10, s.protection_expires)
	end)

	it("decays contributions over time", function()
		-- half-life of 10s: alice's 100 damage at t=0 is worth 50 at t=10,
		-- so bob's fresher 60 damage wins.
		local t = la.new({decay_half_life = 10, protection_duration = 10})
		t:record_damage("mob1", "alice", 100, 0)
		t:record_damage("mob1", "bob", 60, 10)
		local s = t:settle("mob1", 10)
		assert.equal("bob", s.owner)
		assert.near(50, s.contributions.alice, 1e-9)
		assert.near(60, s.contributions.bob, 1e-9)
	end)

	it("decays accumulated weight incrementally between hits", function()
		local t = la.new({decay_half_life = 10, protection_duration = 10})
		-- 100 at t=0 and 100 at t=10: 100 * 0.5 + 100 = 150 at t=10.
		t:record_damage("mob1", "alice", 100, 0)
		t:record_damage("mob1", "alice", 100, 10)
		local s = t:settle("mob1", 10)
		assert.near(150, s.contributions.alice, 1e-9)
	end)

	it("breaks full ties deterministically by first hit", function()
		local t = la.new({decay_half_life = 10, protection_duration = 10})
		t:record_damage("mob1", "alice", 50, 0)
		t:record_damage("mob1", "bob", 50, 0)
		t:record_damage("mob1", "carol", 50, 0)
		local s = t:settle("mob1", 0)
		assert.equal("alice", s.owner)
		assert.equal(s.contributions.alice, s.contributions.bob)
		assert.equal(s.contributions.bob, s.contributions.carol)
	end)

	it("handles targets with zero contributors", function()
		local t = la.new()
		local s = t:settle("ghost", 5)
		assert.is_nil(s.owner)
		assert.is_nil(s.protection_expires)
		assert.same({}, s.contributions)
		-- No protection: anyone may pick up immediately.
		assert.is_true(t:can_pickup("ghost", "alice", 5))
		assert.same({}, t:get_disputes())
	end)

	it("blocks non-owners during the protection period and logs disputes", function()
		local t = la.new({protection_duration = 10})
		t:record_damage("mob1", "alice", 100, 0)
		t:settle("mob1", 0)
		-- Owner may pick up during protection.
		assert.is_true(t:can_pickup("mob1", "alice", 5))
		-- Others may not, and each attempt is recorded as a dispute.
		assert.is_false(t:can_pickup("mob1", "bob", 5))
		assert.is_false(t:can_pickup("mob1", "carol", 6))
		local disputes = t:get_disputes()
		assert.equal(2, #disputes)
		assert.same({target_id = "mob1", owner = "alice", offender = "bob", time = 5},
			disputes[1])
		assert.equal("carol", disputes[2].offender)
		-- After expiry anyone may pick up, without new disputes.
		assert.is_true(t:can_pickup("mob1", "bob", 10))
		assert.equal(2, #t:get_disputes())
	end)

	it("keeps ownership and protection for offline contributors", function()
		local t = la.new({protection_duration = 10})
		t:record_damage("mob1", "alice", 100, 0)
		t:record_damage("mob1", "bob", 50, 0)
		local online = {bob = true}
		local s = t:settle("mob1", 0, function(name) return online[name] or false end)
		-- Alice is offline but still wins and is still protected.
		assert.equal("alice", s.owner)
		assert.is_false(s.owner_online)
		assert.equal(10, s.protection_expires)
		assert.is_false(t:can_pickup("mob1", "bob", 5))
		assert.equal(1, #t:get_disputes())
	end)

	it("settles 100 targets with 20 contributors each in under 2 ms", function()
		local t = la.new()
		for target = 1, 100 do
			for contributor = 1, 20 do
				t:record_damage("mob" .. target, "player" .. contributor,
					contributor, contributor * 0.01)
			end
		end
		local start = os.clock()
		for target = 1, 100 do
			t:settle("mob" .. target, 1)
		end
		local elapsed = os.clock() - start
		assert.is_true(elapsed < 0.002,
			("settlement took %.3f ms, expected < 2 ms"):format(elapsed * 1e3))
	end)
end)
