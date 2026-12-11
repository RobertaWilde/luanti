# trade_escrow

`trade_escrow` is a crash-safe two-player trade mod for Luanti. It keeps item movement and trade journal state in one deterministic state machine, so a disconnected player cannot leave items in an unknown half-trade.

The implementation is split into a Lua-only transaction core (`core/engine.lua`), a JSON codec (`core/codec.lua`), and the Luanti adapter/command layer (`init.lua`). The core has no Luanti dependency and is exercised directly by standalone Lua tests.

## Requirements covered

- **断线重连后交易状态守恒**: An open trade only records a snapshot and an in-memory slot lock. It never removes items before both players confirm. `register_on_leaveplayer` cancels the player's open trades and releases every lock; source stacks are unchanged or restored from the persisted offer. A new trade can start immediately after cleanup.
- **服务器 CPU 不超过基线 1.2 倍**: Inventory action checks use an `O(1)` map from `player:list:index` to trade id. Deadline expiry uses a min-heap instead of scanning all trades for every inventory action. Journal work is bounded per trade and phase progress is kept in memory; only the commit WAL and final deletion are forced to disk in the core protocol.
- **崩溃后恢复到一致状态**: Entering `committing` writes the full trade record and calls `core.flush_mod_storage()`. Inventory changes carry idempotency markers/tokens, both player inventories are flushed with `core.flush_player()`, and the journal is deleted only after the outcome is durable. Startup loads journals; open records are cleaned up and committing records are finalized when both players are available again.
- **一千笔并发交易无重复扣减**: Every trade has a unique id and delivery/deduction tokens. Repeated confirmations return the completed receipt; recovery reconciles already-applied deductions and deliveries instead of replaying them blindly. The harness shuffles 1000 two-player confirmations and verifies global item counts and source slots.
- **连续运行一天不出现悬挂交易**: Trades have a deadline and the global step drains expired heap entries. Committing failures stay in `pending_commits` and are retried from the join hook and periodic step. The virtual one-day soak advances 24 hourly ticks over 50 trades and asserts zero active trades, journals and locks.

## State machine

```text
open -- offer A/B --> open with locked slots
open -- confirm A/B --> committing
committing -- deduct A/B --> deliver B->A / A->B
           -- flush players --> remove WAL --> completed

open -- disconnect / cancel / deadline --> canceled and WAL removed
committing -- process crash --> recovery finalizes idempotently
open -- process restart --> canceled as restart cleanup
```

A network disconnect is handled as a safe abort because no item has been moved while the trade is still `open`. A crash during `committing` is handled as forward recovery, not rollback.

## Persistence boundaries

Luanti's mod storage keeps writes inside a SQLite transaction that is normally committed on `server_map_save_interval`. The patch in `src/script/lua_api/l_server.cpp` adds:

- `core.flush_mod_storage()`: commits the current mod-storage transaction and starts a new one.
- `core.flush_player(name)`: immediately saves a connected player's inventory and metadata through `ServerEnvironment::savePlayer`.

The mod calls these boundaries around the WAL commit and player inventory durability points. On an unmodified engine without the new functions, the Lua mod still loads and runs, but strict crash durability depends on the engine's periodic save interval; the standalone crash tests do not require the C++ build.

If the recipient's main inventory is full, delivered stacks go to the persisted player list `trade_escrow_mailbox` (default 32 slots). Players can open it with `/trade mailbox`. If both main and mailbox are full, the committing journal remains and the retry loop completes the delivery after space appears.

## Commands

```text
/trade open <player>
/trade offer <trade_id> <main_slot> [count]
/trade confirm <trade_id>
/trade cancel <trade_id>
/trade status <trade_id>
/trade mailbox
```

Slots are 1-based indices in the player's `main` inventory list. Omitting `count` offers the whole stack; a partial count preserves the remaining stack and its metadata. `cancel` and `status` only accept a participant of the trade; disconnect, timeout and crash recovery use internal system paths.

## Settings

Add these to `world.mt` or `minetest.conf` if different from the defaults:

```ini
trade_escrow_ttl = 300
trade_escrow_sweep_interval = 1
trade_escrow_mailbox_size = 32
```

Enable the mod in a world with:

```ini
load_mod_trade_escrow = true
```

The directory is already inside this repository's `mods/` tree. For another Luanti checkout, copy `mods/trade_escrow` into the world's `mods/` directory or the server mod path.

## Verification

Run the complete standalone suite:

```bash
bash mods/trade_escrow/tests/run.sh 1000
```

The script honors `LUA=/path/to/lua`; otherwise it searches for `lua5.4`, `lua5.3`, `lua5.2`, `lua5.1`, `luajit`, `lua`, and the Lua 5.1 runner retained at `/tmp/te-lua/lua`. If none is available, it builds a temporary Lua 5.1 runner from the bundled `lib/lua/src` sources with `cc`.

Current results in the development container:

- `tests/harness.lua`: `78 passed, 0 failed`, including conservation, disconnect, timeout, three crash boundaries, flush failure, mailbox overflow, participant authorization, 1000 shuffled trades and the 24-hour virtual soak.
- `tests/engine_smoke.lua`: `30 passed, 0 failed`, loading the real `init.lua` with a mocked Luanti API and driving registered hooks and chat commands.
- `tests/adapter_smoke.lua`: `20 passed, 0 failed`, exercising the real Luanti adapter shape with mock `ItemStack`, `InvRef`, player objects and flush APIs.
- `tests/benchmark.lua 1000`: `BENCHMARK result=ok`; the Lua 5.1 interpreter measured about `506.8 ms` CPU for 1000 commits (`506.8 us/trade`), `2000` storage flushes total (two per trade), and about `590 ns` per guarded inventory-action lookup in a 100000-call microbenchmark.

Those numbers measure the Lua core and fake adapters, not a full Luanti server CPU ratio. For the production `1.2x` SLO, measure the real server with the same 1000-trade client workload and compare an idle/baseline run against the trade-enabled run:

```bash
pidstat -u 1 -p "$(pidof luantiserver)" > baseline-cpu.txt
# run the 1000-trade workload
pidstat -u 1 -p "$(pidof luantiserver)" > trade-cpu.txt
```

Compare the mean `%CPU` from the two files. The implementation avoids quadratic scans and repeated full-trade traversals; the remaining per-trade cost is bounded by the small JSON journal, hash-map lock lookup and a constant number of durable boundaries.

## Files

- `mods/trade_escrow/init.lua`: Luanti API adapter, registration, commands, mailbox and periodic loops.
- `mods/trade_escrow/core/engine.lua`: transaction state machine, WAL phases, recovery, lock index and deadline heap.
- `mods/trade_escrow/core/codec.lua`: dependency-free JSON encode/decode for journals.
- `mods/trade_escrow/tests/harness.lua`: deterministic fault and scale acceptance suite.
- `mods/trade_escrow/tests/engine_smoke.lua`: real mod entry wiring test with a mocked `core`.
- `mods/trade_escrow/tests/adapter_smoke.lua`: adapter-level test for `ItemStack`, `InvRef`, hooks and flush calls.
- `mods/trade_escrow/tests/benchmark.lua`: 1000-trade performance and conservation check.
- `mods/trade_escrow/tests/fake_world.lua`: in-memory storage and inventory used by tests.
- `src/script/lua_api/l_server.cpp` and `src/script/lua_api/l_server.h`: immediate mod-storage and player flush APIs.
- `doc/lua_api.md`: API documentation for the flush functions.
