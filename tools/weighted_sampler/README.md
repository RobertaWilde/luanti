# 权重抽样组件

面向掉落表的有界、线程安全权重抽样组件。C++17 核心为 header-only，Lua 模块可直接被 Luanti 内置掉落逻辑或模组调用。

## 文件

- `src/util/weighted_sampler.h`：C++17 核心，包含不可变快照、alias/累计抽样、热更新槽和有界注册表。
- `src/unittest/test_weighted_sampler.cpp`：接入 Luanti Catch2 测试体系的单元/并发测试。
- `builtin/common/weighted_sampler.lua`：Lua 5.1/LuaJIT 兼容实现；`builtin/init.lua` 将其暴露为 `core.weighted_sampler`。
- `builtin/common/tests/weighted_sampler_spec.lua`：Busted 规格，覆盖分布、拒绝、热更新和注册表上限。
- `tools/weighted_sampler/weighted_sampler_check.cpp`：大规模分布、异常输入、篡改隔离、千线程和热更新竞争验收。
- `tools/weighted_sampler/weighted_sampler_bench.cpp`：与经典线性累计扫描的开销对比。
- `tools/weighted_sampler/run_lua_spec.lua`：不依赖 Busted 的 Lua 规格运行器。
- `tools/weighted_sampler/run_checks.sh`：一键运行上述检查。

## C++ 调用

```cpp
#include "util/weighted_sampler.h"

using namespace drop_weight;

std::vector<double> weights = {100.0, 1.0, 0.0};
Config config; // 默认最多 4096 项、256 KiB 抽样状态、单权重 <= 1e20
Report report;

auto table = WeightedSampler::create(
		weights.data(), weights.size(), config, &report);
if (!table) {
	// report.error / report.index / report.message 可直接记录或上报
	return;
}

SampleResult result = table->sample(); // 线程局部 FastRng，无共享随机状态
if (result.ok()) {
	std::size_t item_index = result.index;
}
```

需要固定随机序列时：

```cpp
FastRng rng(0x76656);
SampleResult result = table->sample(rng);
```

若掉落系统已有 Luanti `PcgRandom`（`next()` 返回 `u32`），可使用：

```cpp
SampleResult result = table->sampleU32Rng(pcg);
```

## 热更新与注册表

```cpp
HotWeightedTable hot(table);
PublishResult update = hot.update(new_weights.data(), new_count);
if (!update.accepted) {
	// 非法新表不会替换当前快照；继续使用上一张有效表
	log_error(errorName(update.error));
}

auto sample = hot.sample();
```

```cpp
BoundedWeightedTableRegistry registry;
registry.publish("default:stone_drop", weights.data(), weights.size());
std::shared_ptr<HotWeightedTable> table = registry.table("default:stone_drop");
```

`WeightedSampler` 创建时复制并校验权重，之后所有抽样只读不可变快照；调用方随后修改或释放原数组不会影响已发布表。

## Lua 调用

```lua
local drops = {
	{ name = "default:cobble", weight = 100 },
	{ name = "default:diamond", weight = 1 },
	{ name = "default:air", weight = 0 },
}

local sampler, weights = core.weighted_sampler.for_entries(drops, "weight")
local chosen = drops[sampler:sample()]
```

也可以只传数值权重数组，由掉落系统保持候选物品数组与下标对齐：

```lua
local sampler = assert(core.weighted_sampler.new({100, 1, 0}))
local index = sampler:sample()
```

Lua 侧同样提供 `WeightedSampler.hot` 和 `WeightedSampler.registry`。Lua 5.1 与 LuaJIT 均可运行；测试使用注入的确定性 Park-Miller RNG，不依赖 `math.random` 实现。

## 分布与溢出处理

- 先按表内最大正权重缩放，再用 Kahan 补偿求和；不直接累加原始权重，因此多个超大权重导致朴素总和溢出时，比例仍保持不变。
- 零权重保留在表中但不会成为抽样结果；别名表构造时将零槽位导向正权重项。
- 1–2 项的极小表使用归一化累计扫描，保持与现有实现相同的开销级别；3 项及以上使用 O(1) alias 表。
- C++ 大表路径用一次 64 位随机数和 128 位乘法同时得到均匀槽位与槽内比较值，避免共享 RNG 锁。
- 分布验收使用 Pearson 卡方检验，并对零期望项单独要求计数严格为 0。

## 硬上限与拒绝

C++ 默认限制：

- 每张表最多 `4096` 项；编译期绝对硬上限 `100000` 项。
- 每张表 alias 状态默认预算 `256 KiB`；绝对状态预算 `64 MiB`。
- 单个权重默认不得超过 `1e20`；可通过 `Config.max_weight` 显式调整，但必须为有限正数。
- 注册表默认最多 `64` 张表、键长最多 `128`、总抽样状态 `16 MiB`；绝对上限分别为 `1024`、`1024`、`256 MiB`。

可观测拒绝码包括 `EmptyTable`、`NoPositiveWeight`、`NegativeWeight`、`NonFiniteWeight`、`WeightTooLarge`、`EntryLimitExceeded`、`StateBudgetExceeded`、`InvalidConfig`、`CapacityExceeded` 等。非法热更新只返回失败并增加拒绝计数，不会破坏上一张有效表。

## 并发模型

- `WeightedSampler` 快照在创建后不可变，`sample*` 不修改对象状态。
- 默认 `sample()` 使用 `thread_local FastRng`，每个线程拥有独立随机状态。
- `HotWeightedTable` 通过原子 `shared_ptr` 发布快照；抽样线程先取得局部 `shared_ptr`，更新线程替换原子指针，旧快照仍可被在途抽样安全使用。
- 注册表仅在查找/插入/删除映射时持有短互斥锁；实际抽样在锁外进行。
- ThreadSanitizer 验收包含 16 个读者线程、6667 次有效/无效交替热更新和 1000 个调用方各 100 次抽样。

## 验证

```bash
./tools/weighted_sampler/run_checks.sh
```

该脚本运行：

	- 420097 项 C++ 检查，覆盖均匀、极偏、零权重、整数/浮点总和溢出、n=32 正权 alias、n=32 半数零权重 alias、异常输入、篡改隔离、有界注册表、16 线程并发、1000 调用方和热更新竞争。
	- 经典线性累计扫描基准；最终脚本固定 CPU 运行中各表大小中位数比值最差为 `1.02656`，满足 `<= 1.05`。
	- 10 个 Lua Busted 风格规格。
	- 项目 Catch2 测试，实际运行 `3` 个测试用例、约 226 万次断言。

额外 sanitizer 日志位于 `artifacts/verification/`：

- `weighted-check-normal.log`
- `weighted-check-asan-ubsan.log`
- `weighted-check-tsan.log`
- `weighted-bench-pinned.log`
- `weighted-lua-spec.log`
- `weighted-catch.log`
- `run-checks.log`
- `weighted-sampler-verification.zh-CN.md`
