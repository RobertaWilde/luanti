#include "test.h"

#include "chunk_load_scheduler.h"

#include <algorithm>
#include <chrono>
#include <vector>

namespace
{

ChunkLoadContext stationaryContext(u64 now_us)
{
	ChunkLoadContext context;
	context.now_us = now_us;
	context.gravity = v3f(0.0f, 0.0f, 0.0f);
	context.view_direction = v3f(0.0f, 0.0f, 1.0f);
	return context;
}

ChunkLoadContext fallingContext(u64 now_us)
{
	ChunkLoadContext context;
	context.player_position = v3f(0.0f, 10.0f, 0.0f);
	context.camera_position = v3f(0.0f, 10.1f, 0.0f);
	context.velocity = v3f(0.0f, -3.0f, 0.0f);
	context.view_direction = v3f(0.0f, -1.0f, 0.0f);
	context.gravity = v3f(0.0f, -1.226f, 0.0f);
	context.prediction_horizon = 3.0f;
	context.now_us = now_us;
	return context;
}

double sortMicros(ChunkLoadScheduler &scheduler)
{
	const auto start = std::chrono::steady_clock::now();
	scheduler.sortOrder();
	const auto end = std::chrono::steady_clock::now();
	return std::chrono::duration<double, std::micro>(end - start).count();
}

} // namespace

class TestChunkLoadScheduler : public TestBase
{
public:
	TestChunkLoadScheduler() { TestManager::registerTestModule(this); }
	const char *getName() { return "TestChunkLoadScheduler"; }

	void runTests(IGameDef *gamedef);

	void testStationaryPlayer();
	void testHighSpeedFall();
	void testReverseMovement();
	void testLoadBufferFull();
	void testUnloadProtection();
	void testTenThousandChunkSortBudget();
};

static TestChunkLoadScheduler g_test_instance;

void TestChunkLoadScheduler::runTests(IGameDef *gamedef)
{
	TEST(testStationaryPlayer);
	TEST(testHighSpeedFall);
	TEST(testReverseMovement);
	TEST(testLoadBufferFull);
	TEST(testUnloadProtection);
	TEST(testTenThousandChunkSortBudget);
}

void TestChunkLoadScheduler::testStationaryPlayer()
{
	ChunkLoadScheduler scheduler;
	scheduler.setContext(stationaryContext(1'000'000));

	const v3s16 near_ahead{0, 0, 1};
	const v3s16 far_ahead{0, 0, 4};
	const v3s16 side{3, 0, 0};
	const v3s16 behind{0, 0, -3};
	for (const v3s16 &pos : {near_ahead, far_ahead, side, behind})
		scheduler.observe(pos, 1'000'000);

	scheduler.updateAndSort();
	const std::vector<v3s16> order = scheduler.orderedPositions();
	UASSERTEQ(size_t, order.size(), 4);
	UASSERT(order[0] == near_ahead);
	UASSERT(order.back() == behind);

	UASSERT(scheduler.find(near_ahead)->sort_key <
			scheduler.find(far_ahead)->sort_key);
	UASSERT(scheduler.find(far_ahead)->sort_key <
			scheduler.find(side)->sort_key);
	UASSERT(scheduler.find(side)->sort_key <
			scheduler.find(behind)->sort_key);
}

void TestChunkLoadScheduler::testHighSpeedFall()
{
	ChunkLoadScheduler scheduler;
	scheduler.setContext(fallingContext(2'000'000));

	const v3s16 landing_near{0, 4, 0};
	const v3s16 landing_far{0, 1, 0};
	const v3s16 horizontal{0, 10, 5};
	const v3s16 above{0, 12, 0};
	for (const v3s16 &pos : {landing_near, landing_far, horizontal, above})
		scheduler.observe(pos, 2'000'000);

	scheduler.updateAndSort();
	const std::vector<v3s16> order = scheduler.orderedPositions();
	UASSERT(order[0] == landing_near || order[0] == landing_far);

	UASSERT(scheduler.find(landing_near)->sort_key <
			scheduler.find(horizontal)->sort_key);
	UASSERT(scheduler.find(landing_far)->sort_key <
			scheduler.find(horizontal)->sort_key);
	UASSERT(scheduler.isProtected(landing_near, 2'500'000));
}

void TestChunkLoadScheduler::testReverseMovement()
{
	ChunkLoadScheduler scheduler;
	ChunkLoadContext context = stationaryContext(3'000'000);
	const v3s16 positive_z{0, 0, 3};
	const v3s16 negative_z{0, 0, -4};
	scheduler.observe(positive_z, 3'000'000);
	scheduler.observe(negative_z, 3'000'000);

	context.velocity = v3f(0.0f, 0.0f, 2.0f);
	context.view_direction = v3f(0.0f, 0.0f, 1.0f);
	scheduler.setContext(context);
	scheduler.updateAndSort();
	UASSERT(scheduler.orderedPositions().front() == positive_z);

	context.velocity = v3f(0.0f, 0.0f, -2.0f);
	context.view_direction = v3f(0.0f, 0.0f, -1.0f);
	scheduler.setContext(context);
	scheduler.updateAndSort();
	UASSERT(scheduler.orderedPositions().front() == negative_z);

	// The velocity reversal remains visible even when the camera has not turned.
	context.view_direction = v3f(0.0f, 0.0f, 1.0f);
	scheduler.setContext(context);
	scheduler.updateAndSort();
	UASSERT(scheduler.find(negative_z)->sort_key <
			scheduler.find(positive_z)->sort_key);
}

void TestChunkLoadScheduler::testLoadBufferFull()
{
	ChunkLoadScheduler scheduler(16);
	scheduler.setBufferCapacity(2);
	scheduler.setContext(stationaryContext(4'000'000));

	std::vector<v3s16> positions;
	for (int i = 0; i < 5; ++i) {
		positions.emplace_back(static_cast<s16>(i), 0, 0);
		scheduler.observe(positions.back(), 4'000'000 + static_cast<u64>(i));
	}
	scheduler.updateAndSort();

	const std::vector<v3s16> first = scheduler.claimPending(10, 4'000'010);
	UASSERTEQ(size_t, first.size(), 2);
	UASSERTEQ(size_t, scheduler.loadingCount(), 2);
	UASSERTEQ(u32, scheduler.availableBufferSlots(), 0);
	UASSERT(scheduler.claimPending(10, 4'000'011).empty());

	scheduler.markLoaded(first[0], 4'000'020);
	UASSERTEQ(u32, scheduler.availableBufferSlots(), 1);
	const std::vector<v3s16> second = scheduler.claimPending(1, 4'000'021);
	UASSERTEQ(size_t, second.size(), 1);
	UASSERT(second[0] != first[0]);
	UASSERT(second[0] != first[1]);
	UASSERTEQ(size_t, scheduler.loadingCount(), 2);
}

void TestChunkLoadScheduler::testUnloadProtection()
{
	ChunkLoadScheduler scheduler;
	scheduler.setContext(fallingContext(5'000'000));

	const v3s16 falling{0, 4, 0};
	const v3s16 stale_loaded{10, 10, 10};
	const v3s16 in_flight{20, 20, 20};
	scheduler.observe(falling, 5'000'000);
	scheduler.observe(stale_loaded, 1);
	scheduler.markLoading(in_flight, 1);
	scheduler.updateAndSort();

	UASSERT(scheduler.isProtected(falling, 6'000'000));
	UASSERT(!scheduler.isProtected(falling, 14'000'001));
	UASSERT(scheduler.isProtected(in_flight, 105'000'000));
	UASSERT(!scheduler.isProtected(stale_loaded, 105'000'000));
}

void TestChunkLoadScheduler::testTenThousandChunkSortBudget()
{
	ChunkLoadScheduler scheduler(12000);
	ChunkLoadContext context;
	context.velocity = v3f(2.0f, -1.5f, 0.75f);
	context.view_direction = v3f(0.2f, -0.8f, 0.56f).normalize();
	context.gravity = v3f(0.0f, -1.226f, 0.0f);
	scheduler.setContext(context);

	for (int i = 0; i < 10000; ++i) {
		const v3s16 pos(
				static_cast<s16>(i % 50),
				static_cast<s16>((i / 50) % 20),
				static_cast<s16>(i / 1000));
		scheduler.observe(pos, static_cast<u64>(i));
	}
	UASSERTEQ(size_t, scheduler.size(), 10000);

	std::vector<double> samples;
	samples.reserve(31);
	for (int i = 0; i < 31; ++i) {
		scheduler.recomputeSortKeys();
		samples.push_back(sortMicros(scheduler));
	}
	std::sort(samples.begin(), samples.end());
	const double median_micros = samples[samples.size() / 2];
	UTEST(median_micros < 2000.0,
			"10k chunk reorder median took %.1f us (limit 2000 us)",
			median_micros);
}
