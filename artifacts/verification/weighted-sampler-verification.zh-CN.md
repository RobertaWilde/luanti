# 权重抽样组件验收报告

日期：2026-12-10

工作区：`/home/dev/feedback/uid76656`

组件：`src/util/weighted_sampler.h`、`builtin/common/weighted_sampler.lua`

## 交付内容

- C++17 header-only 组件：不可变权重快照、自适应累计/alias 抽样、原子热更新槽、有界注册表。
- Lua 5.1/LuaJIT 模块：`core.weighted_sampler`，提供 `new`、`for_entries`、`hot`、`registry`。
- Catch2 测试：`src/unittest/test_weighted_sampler.cpp`，已注册到 `src/unittest/CMakeLists.txt`。
- Busted 规格：`builtin/common/tests/weighted_sampler_spec.lua`，已加入仓库现有 `busted builtin` 测试目录。
- 独立验收与基准：`tools/weighted_sampler/weighted_sampler_check.cpp`、`weighted_sampler_bench.cpp`、`run_checks.sh`。
- 接入加载：`builtin/init.lua` 加载模块，`builtin/common/CMakeLists.txt` 加入安装源列表。
- API 文档：`doc/lua_api.md` 的 Helper functions 增加 `core.weighted_sampler` 用法。

## 需求对照

| 需求 | 实现与证据 | 结果 |
| --- | --- | --- |
| 均匀表分布一致 | 8 项等权，1,000,000 次抽样，卡方 `11.704 < 24.322`；Lua 4 项 400,000 次计数在 95,000–105,000 | 通过 |
| 极偏表分布一致 | `{1,1,998}`，2,000,000 次，卡方 `3.2384 < 13.816`，稀有项计数 2029/2075，期望各 2000 | 通过 |
| 含零权重 | `{0,2,0,8,0}`，1,000,000 次；三个零权重下标计数严格为 0，正项比例约 `0.2/0.8` | 通过 |
| 权重总和溢出 | `{UINT64_MAX,UINT64_MAX}` 与 `{DBL_MAX,DBL_MAX,DBL_MAX}` 均按最大权重缩放；前者 1,000,000 次计数 `500177/499823`，后者卡方 `0.4357` | 通过 |
| alias 大表路径 | 32 项非均匀表，2,000,000 次，卡方 `45.281 < 62.496` 保守临界值 | 通过 |
| 大表零权重 alias | 32 项中 16 个零权重，2,000,000 次卡方 `19.351 < 62.496`，16 个零下标计数严格为 0；Lua 32 项规格同步通过 | 通过 |
| 空表/全零/负权重/NaN/Inf/超大权重 | `weighted_sampler_check.cpp` 与 Catch2/Lua 规格均断言返回错误码且无异常；错误码包括 `EmptyTable`、`NoPositiveWeight`、`NegativeWeight`、`NonFiniteWeight`、`WeightTooLarge` | 通过 |
| 被篡改权重表 | 创建时复制并校验；创建后清空/改写原数组，快照仍可安全抽样 10,000 次；Lua 同样验证调用方突变隔离 | 通过 |
| 并发热更新 | 16 读者线程、10,000 次更新（6667 有效、3333 超大权重拒绝）；最终脚本中读者抽样 11,275,093 次，0 错误；非法更新保留上一张有效表 | 通过 |
| 1000 次并发抽样 | 1000 个线程各 100 次，共 100,000 次，全部成功、0 拒绝 | 通过 |
| 无数据竞争 | ThreadSanitizer 最终运行退出码 0，日志无 `data race`、`ThreadSanitizer` 或运行时错误；420,097 项检查全部通过 | 通过 |
| 内存状态硬上限 | 默认每表 4096 项/256 KiB；绝对上限 100,000 项/64 MiB；注册表默认 64 表、键 128、总状态 16 MiB，并有绝对上限；超限返回 `EntryLimitExceeded`/`StateBudgetExceeded`/`CapacityExceeded` | 通过 |
| 单次开销 <= 现有实现 1.05 倍 | 经典线性累计扫描基准，5 轮中位数比值：n=2 `1.0266`、n=4 `0.6929`、n=8 `0.4746`、n=16 `0.3301`、n=32 `0.3046`、n=64 `0.2045`、n=128 `0.1321`；最差 `1.02656` | 通过 |
| Lua 掉落系统可直接调用 | 仓库自带 Lua 5.1.5 编译运行 10 个规格全部通过；`builtin/init.lua` 暴露 `core.weighted_sampler`；CI 的 Busted 目录会自动发现 `weighted_sampler_spec.lua` | 通过 |

## 复现命令

```bash
./tools/weighted_sampler/run_checks.sh
```

该脚本依次执行 C++ 验收、基准、仓库自带 Lua 5.1 规格和 Catch2 测试。完整输出见 `artifacts/verification/run-checks.log`。

单独 sanitizer 复现：

```bash
g++ -std=c++17 -O1 -g -Isrc -pthread \
  -fsanitize=address,undefined -fno-omit-frame-pointer \
  tools/weighted_sampler/weighted_sampler_check.cpp -o /tmp/ws-asan
ASAN_OPTIONS=detect_leaks=1:halt_on_error=1 \
UBSAN_OPTIONS=halt_on_error=1 /tmp/ws-asan

g++ -std=c++17 -O1 -g -Isrc -pthread -fsanitize=thread \
  tools/weighted_sampler/weighted_sampler_check.cpp -o /tmp/ws-tsan
TSAN_OPTIONS=halt_on_error=1 /tmp/ws-tsan
```

## 日志索引

- `weighted-check-normal.log`：最终代码普通构建，420,097 checks，0 failures。
- `weighted-check-asan-ubsan.log`：AddressSanitizer + UndefinedBehaviorSanitizer，0 failures。
- `weighted-check-tsan.log`：ThreadSanitizer，0 failures、无竞争报告。
- `weighted-bench-pinned.log`：基准结果，`BENCHMARK_BUDGET_PASS`。
- `weighted-lua-spec.log`：Lua 5.1 规格，10 tests，0 failures。
- `weighted-catch.log`：Catch2，3 test cases passed。
- `run-checks.log`：一键脚本完整端到端输出。

## 设计说明

稀有物品概率偏高的典型根因是：直接累加原始权重时发生浮点溢出/精度损失、使用可变共享随机状态、调用方在抽样期间改写表，或热更新后缓存无限增长。本组件把每张表校验并复制为不可变快照，先按最大权重缩放再求和；1–2 项极小表走与旧实现同量级的累计扫描，3 项及以上走 O(1) alias；热更新通过原子 `shared_ptr` 发布新快照，非法表不会覆盖最后一个有效版本。
