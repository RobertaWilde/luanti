-- Loot drop ownership attribution based on damage contribution.
--
-- Tracks a "target -> contributor -> contribution value -> pickup protection
-- expiry" table per damageable target and settles ownership when the target
-- dies. Contribution values are damage amounts weighted by an exponential
-- time decay, so recent damage counts more than stale damage. After
-- settlement the top contributor owns the drops and everyone else is blocked
-- from picking them up until the pickup protection expires ("super pickup
-- protection"). Blocked pickup attempts are recorded as ownership disputes.

core.loot_attribution = {}

local Tracker = {}
local tracker_mt = {__index = Tracker}

local DEFAULTS = {
	-- Seconds after which a contribution's weight is halved. <= 0 disables
	-- time decay (raw damage share is used).
	decay_half_life = 30,
	-- Seconds of exclusive pickup protection granted to the owner after
	-- settlement. <= 0 disables protection.
	protection_duration = 10,
}

-- Create a new tracker. `config` may override any key of DEFAULTS.
function core.loot_attribution.new(config)
	local self = setmetatable({}, tracker_mt)
	config = config or {}
	self.decay_half_life = config.decay_half_life or DEFAULTS.decay_half_life
	self.protection_duration = config.protection_duration or
		DEFAULTS.protection_duration
	-- Live targets: target_id -> {
	--   contributors = {name -> {weight, raw_damage, first_time, last_time, seq}},
	--   seq = <counter for deterministic tie-breaking>,
	-- }
	self.targets = {}
	-- Settled targets: target_id -> settlement table (see Tracker:settle).
	self.settlements = {}
	-- Active pickup protection: target_id -> {owner, expires}.
	self.protected = {}
	-- Ownership dispute log: {{target_id, owner, offender, time}, ...}.
	self.disputes = {}
	return self
end

function Tracker:decay(dt)
	if self.decay_half_life <= 0 or dt <= 0 then
		return 1
	end
	return 2 ^ (-dt / self.decay_half_life)
end

-- Record `amount` damage dealt by `name` to `target_id` at time `time`.
-- The accumulated weight is decayed incrementally so recording is O(1).
function Tracker:record_damage(target_id, name, amount, time)
	assert(type(amount) == "number" and amount > 0,
		"amount must be a positive number")
	local target = self.targets[target_id]
	if not target then
		target = {contributors = {}, seq = 0}
		self.targets[target_id] = target
	end
	local c = target.contributors[name]
	if c then
		c.weight = c.weight * self:decay(time - c.last_time) + amount
		c.raw_damage = c.raw_damage + amount
		c.last_time = time
	else
		target.seq = target.seq + 1
		target.contributors[name] = {
			weight = amount,
			raw_damage = amount,
			first_time = time,
			last_time = time,
			seq = target.seq,
		}
	end
end

-- Settle ownership of `target_id` at time `time` (call this when the target
-- dies). `is_online(name)` is optional and only annotates the result; an
-- offline contributor keeps ownership and pickup protection regardless.
--
-- Returns the settlement table:
-- {
--   target_id, time,
--   contributions = {name -> decayed contribution value},
--   owner = <top contributor or nil when there are no contributors>,
--   owner_online = <bool or nil when unknown/no owner>,
--   protection_expires = <absolute time or nil when unprotected>,
-- }
function Tracker:settle(target_id, time, is_online)
	local settlement = {
		target_id = target_id,
		time = time,
		contributions = {},
		owner = nil,
		owner_online = nil,
		protection_expires = nil,
	}
	local target = self.targets[target_id]
	if target then
		local best_name, best_weight, best_seq
		for name, c in pairs(target.contributors) do
			local weight = c.weight * self:decay(time - c.last_time)
			settlement.contributions[name] = weight
			-- Ties are broken deterministically: earliest first hit wins.
			if not best_name or weight > best_weight or
					(weight == best_weight and c.seq < best_seq) then
				best_name = name
				best_weight = weight
				best_seq = c.seq
			end
		end
		if best_name then
			settlement.owner = best_name
			if is_online then
				settlement.owner_online = not not is_online(best_name)
			end
			if self.protection_duration > 0 then
				settlement.protection_expires = time + self.protection_duration
				self.protected[target_id] = {
					owner = best_name,
					expires = settlement.protection_expires,
				}
			end
		end
		self.targets[target_id] = nil
	end
	self.settlements[target_id] = settlement
	return settlement
end

-- Check whether `name` may pick up the drops of `target_id` at time `time`.
-- Returns true when there is no (longer any) protection or `name` is the
-- owner. A denied attempt by a non-owner during the protection period is
-- recorded as an ownership dispute and returns false.
function Tracker:can_pickup(target_id, name, time)
	local prot = self.protected[target_id]
	if not prot then
		return true
	end
	if time >= prot.expires then
		self.protected[target_id] = nil
		return true
	end
	if name == prot.owner then
		return true
	end
	self.disputes[#self.disputes + 1] = {
		target_id = target_id,
		owner = prot.owner,
		offender = name,
		time = time,
	}
	return false
end

-- Get the recorded ownership disputes (read-only by convention).
function Tracker:get_disputes()
	return self.disputes
end
