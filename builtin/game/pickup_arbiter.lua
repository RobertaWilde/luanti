-- Pickup concurrency arbiter.
--
-- Guarantees that a single dropped item can be picked up by at most one
-- player: the pickup must atomically acquire a claim on the item first,
-- the losing side is rolled back. Every arbitration decision is recorded.
--
-- Arbitration table layout ("item - occupier - occupied at - status"):
--   claims[item_id] = {
--       owner  = <occupier name>,
--       time   = <occupation timestamp, microseconds>,
--       status = "pending" | "committed" | "rolled_back" | "released" | "expired",
--   }

local arbiter = {}
core.pickup_arbiter = arbiter

-- How long a pending claim may stay unresolved before it expires.
local claim_timeout = tonumber(core.settings:get("item_pickup_claim_timeout")) or 5
local CLAIM_TIMEOUT_US = math.floor(claim_timeout * 1e6)

-- Ring buffer capacity for arbitration records.
local RECORDS_MAX = 1024

local claims = {}

local records = {}
local records_next = 1
local records_count = 0

local function record(item_id, player, action, detail)
	records[records_next] = {
		item = item_id,
		player = player,
		action = action,
		time = core.get_us_time(),
		detail = detail,
	}
	records_next = records_next % RECORDS_MAX + 1
	if records_count < RECORDS_MAX then
		records_count = records_count + 1
	end
end

-- Atomically occupy an item. Only one occupier can hold a pending claim;
-- everyone else fails and must roll back their pickup attempt.
-- Returns true on success (plus "acquired"/"already_owned"), false on denial.
function arbiter.acquire(item_id, player)
	local now = core.get_us_time()
	local claim = claims[item_id]
	if claim and claim.status == "pending" then
		if claim.owner == player then
			-- Same player picking up again: idempotent, let them proceed.
			record(item_id, player, "reacquire")
			return true, "already_owned"
		end
		if now - claim.time < CLAIM_TIMEOUT_US then
			-- Claim is held by someone else: deny, caller rolls back.
			record(item_id, player, "deny", claim.owner)
			return false, "claimed"
		end
		-- Claim timed out: take it over forcibly.
		record(item_id, claim.owner, "expire", player)
	end
	claims[item_id] = {owner = player, time = now, status = "pending"}
	record(item_id, player, "acquire")
	return true, "acquired"
end

-- Mark a pending claim as successfully completed and free the item id.
function arbiter.commit(item_id, player)
	local claim = claims[item_id]
	if not claim or claim.owner ~= player then
		record(item_id, player, "commit_rejected")
		return false
	end
	claim.status = "committed"
	record(item_id, player, "commit")
	claims[item_id] = nil
	return true
end

-- Roll back a failed pickup attempt and free the item id.
function arbiter.rollback(item_id, player)
	local claim = claims[item_id]
	if not claim or claim.owner ~= player then
		return false
	end
	claim.status = "rolled_back"
	record(item_id, player, "rollback")
	claims[item_id] = nil
	return true
end

-- The item was destroyed (TTL, merge, unloaded, ...): drop any claim on it.
function arbiter.release(item_id, reason)
	local claim = claims[item_id]
	if not claim then
		return false
	end
	claim.status = "released"
	record(item_id, claim.owner, "release", reason)
	claims[item_id] = nil
	return true
end

-- The occupier disconnected: free everything they hold so others can pick up.
function arbiter.release_player(player)
	for item_id, claim in pairs(claims) do
		if claim.owner == player then
			claim.status = "owner_gone"
			record(item_id, player, "owner_disconnect")
			claims[item_id] = nil
		end
	end
end

-- Expire claims that stayed pending for too long.
function arbiter.sweep()
	local now = core.get_us_time()
	for item_id, claim in pairs(claims) do
		if claim.status == "pending" and now - claim.time >= CLAIM_TIMEOUT_US then
			claim.status = "expired"
			record(item_id, claim.owner, "expire")
			claims[item_id] = nil
		end
	end
end

function arbiter.get_claim(item_id)
	return claims[item_id]
end

-- Arbitration records in chronological order (oldest first).
function arbiter.get_records()
	local out = {}
	for i = 1, records_count do
		out[i] = records[(records_next - i - 1) % RECORDS_MAX + 1]
	end
	-- out is newest-first now; reverse it
	local n = #out
	for i = 1, math.floor(n / 2) do
		out[i], out[n - i + 1] = out[n - i + 1], out[i]
	end
	return out
end

function arbiter.get_record_count()
	return records_count
end

-- Test helper: wipe all state.
function arbiter.reset()
	for k in pairs(claims) do
		claims[k] = nil
	end
	for k in pairs(records) do
		records[k] = nil
	end
	records_next = 1
	records_count = 0
end

core.register_on_leaveplayer(function(player)
	arbiter.release_player(player:get_player_name())
end)

local sweep_timer = 0
core.register_globalstep(function(dtime)
	sweep_timer = sweep_timer + dtime
	if sweep_timer >= 1 then
		sweep_timer = 0
		arbiter.sweep()
	end
end)
