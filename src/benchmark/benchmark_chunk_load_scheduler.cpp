#include "catch.h"

#include "chunk_load_scheduler.h"

TEST_CASE("benchmark_chunk_load_scheduler")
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
	scheduler.updateAndSort();

	BENCHMARK_ADVANCED("chunk_scheduler_sort_10000")(
			Catch::Benchmark::Chronometer meter)
	{
		scheduler.recomputeSortKeys();
		meter.measure([&] {
			scheduler.sortOrder();
		});
	};

	BENCHMARK_ADVANCED("chunk_scheduler_update_and_sort_10000")(
			Catch::Benchmark::Chronometer meter)
	{
		meter.measure([&] {
			scheduler.updateAndSort();
		});
	};
}
