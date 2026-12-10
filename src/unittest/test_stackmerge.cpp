// Luanti
// SPDX-License-Identifier: LGPL-2.1-or-later

#include "test.h"

#include <atomic>
#include <chrono>
#include <thread>
#include <vector>

#include "gamedef.h"
#include "inventory.h"
#include "itemdef.h"
#include "stackmerge.h"
#include "dummygamedef.h"
#include "log.h"

class TestStackMerge : public TestBase {
public:
	TestStackMerge() { TestManager::registerTestModule(this); }
	const char *getName() { return "TestStackMerge"; }

	void runTests(IGameDef *gamedef);

	void testConservationFullStack(const IItemDefManager *idef);
	void testConservationPartial(const IItemDefManager *idef);
	void testConservationCrossSlot(const IItemDefManager *idef);
	void testConservationStackLimit(const IItemDefManager *idef);
	void testRobustness(const IItemDefManager *idef);
	void testDuplicateRequests(const IItemDefManager *idef);
	void testConcurrency(const IItemDefManager *idef);
	void testBenchmark(const IItemDefManager *idef);

	static u64 totalCount(const InventoryList *list)
	{
		u64 total = 0;
		for (u32 i = 0; i < list->getSize(); i++)
			total += list->getItem(i).count;
		return total;
	}
};

static TestStackMerge g_test_instance;

void TestStackMerge::runTests(IGameDef *gamedef)
{
	DummyGameDef *g = dynamic_cast<DummyGameDef*>(gamedef);
	sanity_check(g);

	const IItemDefManager *idef = g->getItemDefManager();

	TEST(testConservationFullStack, idef);
	TEST(testConservationPartial, idef);
	TEST(testConservationCrossSlot, idef);
	TEST(testConservationStackLimit, idef);
	TEST(testRobustness, idef);
	TEST(testDuplicateRequests, idef);
	TEST(testConcurrency, idef);
	TEST(testBenchmark, idef);
}

// Situation 1: destination stack is already full
void TestStackMerge::testConservationFullStack(const IItemDefManager *idef)
{
	ItemStack dst("default:dirt", 99, 0, idef);
	ItemStack src("default:dirt", 10, 0, idef);
	const u64 before = (u64)dst.count + src.count;

	StackMergeResult res = StackMerge::mergeStacks(dst, src, idef);

	UASSERT(res.status == StackMergeStatus::Rejected);
	UASSERTEQ(u32, res.moved, 0);
	UASSERTEQ(u64, (u64)dst.count + src.count, before);
	UASSERTEQ(u32, dst.count, 99);
	UASSERTEQ(u32, src.count, 10);
}

// Situation 2: only part of the source fits
void TestStackMerge::testConservationPartial(const IItemDefManager *idef)
{
	ItemStack dst("default:dirt", 90, 0, idef);
	ItemStack src("default:dirt", 20, 0, idef);
	const u64 before = (u64)dst.count + src.count;

	StackMergeResult res = StackMerge::mergeStacks(dst, src, idef);

	UASSERT(res.status == StackMergeStatus::Partial);
	UASSERTEQ(u32, res.moved, 9);
	UASSERTEQ(u32, dst.count, 99);
	UASSERTEQ(u32, src.count, 11);
	UASSERTEQ(u64, (u64)dst.count + src.count, before);
}

// Situation 3: full merge across two slots of one list, and across lists
void TestStackMerge::testConservationCrossSlot(const IItemDefManager *idef)
{
	InventoryList list_a("a", 4, idef);
	InventoryList list_b("b", 2, idef);
	list_a.getItem(0) = ItemStack("default:dirt", 50, 0, idef);
	list_a.getItem(2) = ItemStack("default:dirt", 30, 0, idef);
	list_b.getItem(1) = ItemStack("default:dirt", 7, 0, idef);
	const u64 before = totalCount(&list_a) + totalCount(&list_b);

	// Within one list
	StackMergeResult res = StackMerge::mergeSlots(&list_a, 0, &list_a, 2, idef);
	UASSERT(res.status == StackMergeStatus::Merged);
	UASSERTEQ(u32, res.moved, 30);
	UASSERTEQ(u32, list_a.getItem(0).count, 80);
	UASSERT(list_a.getItem(2).empty());

	// Across two lists
	res = StackMerge::mergeSlots(&list_a, 0, &list_b, 1, idef);
	UASSERT(res.status == StackMergeStatus::Merged);
	UASSERTEQ(u32, res.moved, 7);
	UASSERTEQ(u32, list_a.getItem(0).count, 87);
	UASSERT(list_b.getItem(1).empty());

	UASSERTEQ(u64, totalCount(&list_a) + totalCount(&list_b), before);
}

// Situation 4: stack limit is the hard ceiling, even for oversized sources
void TestStackMerge::testConservationStackLimit(const IItemDefManager *idef)
{
	// Oversized source (e.g. tampered or legacy data): 200 of a 99-max item
	ItemStack dst("default:dirt", 50, 0, idef);
	ItemStack src("default:dirt", 1, 0, idef);
	src.count = 200;
	const u64 before = (u64)dst.count + src.count;

	StackMergeResult res = StackMerge::mergeStacks(dst, src, idef);

	UASSERT(res.status == StackMergeStatus::Partial);
	UASSERTEQ(u32, res.moved, 49);
	UASSERTEQ(u32, dst.count, 99); // capped at the stack limit
	UASSERTEQ(u32, src.count, 151);
	UASSERTEQ(u64, (u64)dst.count + src.count, before);

	// Oversized source onto an empty slot moves whole, nothing is lost
	ItemStack empty;
	res = StackMerge::mergeStacks(empty, src, idef);
	UASSERT(res.status == StackMergeStatus::Merged);
	UASSERTEQ(u32, res.moved, 151);
	UASSERTEQ(u32, empty.count, 151);
	UASSERT(src.empty());
}

// Negative counts, oversized stacks, tampered slots, out-of-range indices
void TestStackMerge::testRobustness(const IItemDefManager *idef)
{
	// A negative count deserializes as a huge u16 (see TestInventory).
	// Merging it must not overflow the destination or lose items.
	ItemStack dst("default:dirt", 90, 0, idef);
	ItemStack src;
	std::istringstream is("default:dirt -6", std::ios::binary);
	src.deSerialize(is, idef);
	UASSERTEQ(u32, src.count, UINT16_MAX - 6 + 1);
	const u64 before = (u64)dst.count + src.count;

	StackMergeResult res = StackMerge::mergeStacks(dst, src, idef);
	UASSERT(res.status == StackMergeStatus::Partial);
	UASSERTEQ(u32, res.moved, 9);
	UASSERTEQ(u32, dst.count, 99);
	UASSERTEQ(u64, (u64)dst.count + src.count, before);

	// Tampered stack: count without a name
	ItemStack ghost;
	ghost.count = 5;
	ItemStack target("default:dirt", 10, 0, idef);
	ItemStack target_copy = target;
	res = StackMerge::mergeStacks(target, ghost, idef);
	UASSERT(res.status == StackMergeStatus::Rejected);
	UASSERT(target == target_copy);

	// Tampered stack: name without a count
	ItemStack hollow;
	hollow.name = "default:dirt";
	res = StackMerge::mergeStacks(target, hollow, idef);
	UASSERT(res.status == StackMergeStatus::Rejected);
	UASSERT(target == target_copy);

	// Tampered destination is rejected as well
	res = StackMerge::mergeStacks(ghost, target, idef);
	UASSERT(res.status == StackMergeStatus::Rejected);
	UASSERTEQ(u32, target.count, 10);

	// Self-merge must not duplicate items
	res = StackMerge::mergeStacks(target, target, idef);
	UASSERT(res.status == StackMergeStatus::Rejected);
	UASSERTEQ(u32, target.count, 10);

	// Different items never merge
	ItemStack stone("default:stone", 3, 0, idef);
	res = StackMerge::mergeStacks(target, stone, idef);
	UASSERT(res.status == StackMergeStatus::Rejected);
	UASSERTEQ(u32, target.count, 10);
	UASSERTEQ(u32, stone.count, 3);

	// Slot-level guards: out-of-range indices and same-slot merges
	InventoryList list("main", 2, idef);
	list.getItem(0) = ItemStack("default:dirt", 10, 0, idef);
	list.getItem(1) = ItemStack("default:dirt", 4, 0, idef);
	const u64 before_list = totalCount(&list);

	UASSERT(!StackMerge::mergeSlots(&list, 5, &list, 0, idef).accepted());
	UASSERT(!StackMerge::mergeSlots(&list, 0, &list, 99, idef).accepted());
	UASSERT(!StackMerge::mergeSlots(&list, 0, &list, 0, idef).accepted());
	UASSERT(!StackMerge::mergeSlots(nullptr, 0, &list, 0, idef).accepted());
	UASSERT(!StackMerge::mergeSlots(&list, 0, nullptr, 0, idef).accepted());
	UASSERTEQ(u64, totalCount(&list), before_list);

	// Tampered slot data inside a list is rejected without side effects
	list.getItem(1).name = "";
	list.getItem(1).count = 8; // count without a name
	UASSERT(!StackMerge::mergeSlots(&list, 0, &list, 1, idef).accepted());
	UASSERTEQ(u32, list.getItem(0).count, 10);
	UASSERTEQ(u32, list.getItem(1).count, 8);
}

// Duplicated merge requests are rejected consistently
void TestStackMerge::testDuplicateRequests(const IItemDefManager *idef)
{
	InventoryList dst_list("dst", 1, idef);
	InventoryList src_list("src", 1, idef);
	src_list.getItem(0) = ItemStack("default:dirt", 10, 0, idef);
	StackMergeService service(idef);

	// First request succeeds
	StackMergeResult res = service.merge(&dst_list, 0, &src_list, 0, 1);
	UASSERT(res.status == StackMergeStatus::Merged);
	UASSERTEQ(u32, res.moved, 10);
	UASSERTEQ(u32, dst_list.getItem(0).count, 10);

	// Replayed request id is rejected, state untouched
	res = service.merge(&dst_list, 0, &src_list, 0, 1);
	UASSERT(res.status == StackMergeStatus::Rejected);
	UASSERTEQ(u32, res.moved, 0);
	UASSERTEQ(u32, dst_list.getItem(0).count, 10);

	// Older ids are rejected as well
	src_list.getItem(0) = ItemStack("default:dirt", 5, 0, idef);
	res = service.merge(&dst_list, 0, &src_list, 0, 1);
	UASSERT(res.status == StackMergeStatus::Rejected);
	UASSERTEQ(u32, src_list.getItem(0).count, 5);

	// A fresh id works again
	res = service.merge(&dst_list, 0, &src_list, 0, 2);
	UASSERT(res.status == StackMergeStatus::Merged);
	UASSERTEQ(u32, dst_list.getItem(0).count, 15);

	// Without replay tracking (id 0) a duplicated request is a harmless
	// no-op: the source is already empty, so it is rejected consistently.
	src_list.getItem(0) = ItemStack("default:dirt", 3, 0, idef);
	res = service.merge(&dst_list, 0, &src_list, 0);
	UASSERT(res.status == StackMergeStatus::Merged);
	res = service.merge(&dst_list, 0, &src_list, 0);
	UASSERT(res.status == StackMergeStatus::Rejected);
	UASSERTEQ(u32, dst_list.getItem(0).count, 18);
	UASSERTEQ(u64, totalCount(&dst_list) + totalCount(&src_list), 18);
}

// 100 players merging concurrently: no races, no items appear or vanish
void TestStackMerge::testConcurrency(const IItemDefManager *idef)
{
	constexpr u32 kPlayers = 100;
	constexpr u32 kMergesPerPlayer = 50;
	constexpr u64 kExpected = (u64)kPlayers * kMergesPerPlayer;

	InventoryList shared("shared", 100, idef); // capacity 100 * 99
	StackMergeService service(idef);
	std::atomic<u64> total_moved{0};

	std::vector<std::thread> threads;
	threads.reserve(kPlayers);
	for (u32 t = 0; t < kPlayers; t++) {
		threads.emplace_back([&, t]() {
			InventoryList src_list("src", 1, idef);
			for (u32 n = 0; n < kMergesPerPlayer; n++) {
				src_list.getItem(0) = ItemStack("default:dirt", 1, 0, idef);
				// Each player merges into its own preferred slot, but
				// all players share one inventory and one service.
				StackMergeResult res = service.merge(&shared, t % 100,
						&src_list, 0);
				UASSERT(res.accepted());
				total_moved += res.moved;
			}
		});
	}
	for (auto &thread : threads)
		thread.join();

	UASSERTEQ(u64, total_moved.load(), kExpected);
	UASSERTEQ(u64, totalCount(&shared), kExpected);
}

// Merge overhead must stay within 1.1x of the existing implementation
void TestStackMerge::testBenchmark(const IItemDefManager *idef)
{
	constexpr u32 kIterations = 1000000;
	constexpr u32 kRounds = 7;

	auto bench = [&](auto &&merge_fn) {
		u64 best = UINT64_MAX;
		volatile u64 sink = 0;
		for (u32 round = 0; round < kRounds; round++) {
			ItemStack dst("default:dirt", 50, 0, idef);
			ItemStack src("default:dirt", 1, 0, idef);
			auto start = std::chrono::steady_clock::now();
			for (u32 i = 0; i < kIterations; i++) {
				sink += merge_fn(dst, src);
				if (dst.count >= 99)
					dst.count = 50;
				if (src.empty())
					src = ItemStack("default:dirt", 1, 0, idef);
			}
			auto end = std::chrono::steady_clock::now();
			u64 elapsed = std::chrono::duration_cast<std::chrono::nanoseconds>(
					end - start).count();
			if (elapsed < best)
				best = elapsed;
		}
		return best;
	};

	// Existing implementation
	u64 legacy_ns = bench([&](ItemStack &dst, ItemStack &src) -> u32 {
		ItemStack leftover = dst.addItem(src, idef);
		u32 moved = src.count - leftover.count;
		src = leftover;
		return moved;
	});
	// New component
	u64 component_ns = bench([&](ItemStack &dst, ItemStack &src) -> u32 {
		return StackMerge::mergeStacks(dst, src, idef).moved;
	});

	double ratio = (double)component_ns / (double)legacy_ns;
	rawstream << "StackMerge benchmark: legacy " << legacy_ns << " ns, component "
			<< component_ns << " ns, ratio " << ratio << std::endl;
	UTEST(ratio <= 1.1, "merge overhead ratio %.3f exceeds 1.1", ratio);
}
