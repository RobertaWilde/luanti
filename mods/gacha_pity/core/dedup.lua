-- Item identity and de-duplication logic.
--
-- The same logical item can appear in several pools. A draw that returns an
-- item the player already received must not advance the shared pity counter
-- a second time. Two items count as the same output only when both the item
-- name and its quality match: same name, different rarity = distinct output.

local gacha_pity = rawget(_G, "gacha_pity") or {}
rawset(_G, "gacha_pity", gacha_pity)

local dedup = {}
gacha_pity.dedup = dedup

-- "\0" cannot occur in registered Minetest item names, so name\0rarity is a
-- collision-free composite key even when rarity is an empty string.
function dedup.make_key(item_name, rarity)
	return tostring(item_name) .. "\0" .. tostring(rarity or "")
end

-- True when an incoming draw output is a repeat of the stored last output.
-- Only the last output is tracked: pity counts distinct item *outputs*, so a
-- re-roll that repeats the item is ignored, while a later different item is
-- counted normally.
function dedup.is_duplicate(stored_row, item_name, rarity)
	if not stored_row then
		return false
	end
	return stored_row.dedup_key == dedup.make_key(item_name, rarity)
end

return dedup
