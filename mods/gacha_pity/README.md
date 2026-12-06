# gacha_pity

Cross-pool shared pity counters for Luanti/Minetest gacha (掉落池) systems.

## Problem solved

A per-pool pity counter resets whenever the player switches banners, which
effectively removes the guarantee. This mod keys every counter by
**(player, item category)** instead of by pool, so progress is shared by all
pools that draw from the same category.

## Persistent table

Every draw updates one row of this table, stored in the player's
`PlayerMetaRef` (SQLite/PostgreSQL on a real server):

| player_name | item_category | cumulative_count | last_output |
| --- | --- | --- | --- |
| alice | weapon | 37 | mod:bow(rare) |
| alice | mount | 4 | mod:horse(common) |

Each row is an O(1) key/value lookup; a small index key enumerates the
categories so table snapshots and full resets stay O(rows). Only the hot row
plus the index are touched per draw, so draw latency is independent of the
number of rows the player owns.

## Rules

- **Shared counter** — all pools with the same `category` advance the same
  row. Switching pools never resets progress.
- **Dedup** — a draw whose output equals the stored `last_output` (same item
  name **and** same rarity) is flagged `duplicate` and does not increment the
  counter. Same name with a different rarity is a distinct, counted output.
- **Pity floor** — when `cumulative_count` reaches `gacha_pity_threshold`
  without a top-rarity result, the next draw is restricted to top-rarity
  entries; the count then redeems to zero.
- **Empty category** — `nil`, empty or whitespace-only categories collapse
  onto the configurable `gacha_pity_default_category` instead of producing a
  nil/empty key.
- **Overflow** — counts saturate at `2^53 - 1`, the largest exactly
  representable Lua 5.1/LuaJIT integer, and malformed stored values are
  clamped on read and write.
- **Concurrency** — per-category locks plus an epoch guard. A `reset` while a
  draw is in flight invalidates the stale draw, which retries against the
  fresh row and can never resurrect pre-reset state.

## API

```lua
gacha_pity.register_pool(name, category, {
    { item = "mod:sword", rarity = "top",    weight = 1  },
    { item = "mod:bow",   rarity = "rare",   weight = 10 },
    { item = "mod:scrap", rarity = "common", weight = 89 },
})

local result = gacha_pity.draw(player, "banner_alpha")
-- result: { item, rarity, category, pity_forced, duplicate,
--           cumulative_count, last_output }

gacha_pity.reset(player)             -- every category
gacha_pity.reset(player, "weapon")   -- one category
gacha_pity.get_table(player)         -- array of the four columns
gacha_pity.get_row(player, "weapon")
```

Chat commands: `/gacha_draw <pool>`, `/gacha_table`, `/gacha_reset [category]`.

## Testing

The core is plain Lua 5.1 and runs without a Luanti server using any Lua 5.1
or LuaJIT interpreter:

```
lua mods/gacha_pity/tests/harness.lua     # 41 correctness/edge-case checks
lua mods/gacha_pity/tests/benchmark.lua   # 100k-player SLA benchmark
```

Benchmark result on the reference machine: with a fully materialised 200-row
table, 100,000 measured draws show a max latency of ~1.2 ms (p99 ~0.17 ms),
well inside the 50 ms ceiling; the full 100,000-player × 200-record
population is built and drawn with an 8 MB resident set when streamed one
player at a time, matching how the engine keeps only online players' metadata
in RAM.
