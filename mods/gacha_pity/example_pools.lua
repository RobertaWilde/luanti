-- Demo pools. Two different pools share category "weapon", proving the
-- counter survives a pool switch. A third pool uses category "mount".

local gacha_pity = rawget(_G, "gacha_pity")
if not gacha_pity or not gacha_pity.register_pool then
	return
end

gacha_pity.register_pool("banner_alpha", "weapon", {
	{ item = "gacha_demo:sword_flame", rarity = "top",    weight = 1 },
	{ item = "gacha_demo:bow_storm",   rarity = "rare",   weight = 9 },
	{ item = "gacha_demo:dagger_plain",rarity = "common", weight = 90 },
})

gacha_pity.register_pool("banner_beta", "weapon", {
	{ item = "gacha_demo:spear_frost", rarity = "top",    weight = 1 },
	{ item = "gacha_demo:bow_storm",   rarity = "rare",   weight = 9 },
	{ item = "gacha_demo:dagger_plain",rarity = "common", weight = 90 },
})

gacha_pity.register_pool("mount_banner", "mount", {
	{ item = "gacha_demo:griffin", rarity = "top",    weight = 2 },
	{ item = "gacha_demo:horse",   rarity = "common", weight = 98 },
})

-- Same item name registered at two different rarities: dedup must treat
-- these as distinct outputs.
gacha_pity.register_pool("quality_split", "weapon", {
	{ item = "gacha_demo:bow_storm", rarity = "rare",   weight = 50 },
	{ item = "gacha_demo:bow_storm", rarity = "common", weight = 50 },
})
