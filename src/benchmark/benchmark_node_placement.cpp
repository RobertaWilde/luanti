// Luanti
// SPDX-License-Identifier: LGPL-2.1-or-later

#include "catch.h"

#include "constants.h"
#include "node_placement.h"

namespace {

node_placement::SurfaceHit makeDiagonalHit(u32 index)
{
	const f64 x = static_cast<f64>((index % 97) - 48) * BS;
	const f64 z = static_cast<f64>((index % 89) - 44) * BS;
	return {
		v3d(x, 7.5 * BS, z),
		v3d(1.0, 2.0, 3.0),
	};
}

} // namespace

TEST_CASE("benchmark_node_placement") {
	u32 index = 0;
	BENCHMARK_ADVANCED("resolve_diagonal_surface")(Catch::Benchmark::Chronometer meter) {
		meter.measure([&] {
			return node_placement::resolve(makeDiagonalHit(index++), BS);
		});
	};

	BENCHMARK_ADVANCED("resolve_position_diagonal_surface")(Catch::Benchmark::Chronometer meter) {
		meter.measure([&] {
			return node_placement::resolvePosition(makeDiagonalHit(index++), BS);
		});
	};

	BENCHMARK_ADVANCED("resolve_repeated_10000")(Catch::Benchmark::Chronometer meter) {
		meter.measure([&] {
			volatile s32 checksum = 0;
			for (u32 i = 0; i < 10000; i++) {
				const auto placement =
					node_placement::resolve(makeDiagonalHit(i), BS);
				checksum += placement.above.X + placement.above.Y +
					placement.above.Z;
			}
			return checksum;
		});
	};

	BENCHMARK_ADVANCED("resolve_position_repeated_10000")(Catch::Benchmark::Chronometer meter) {
		meter.measure([&] {
			volatile s32 checksum = 0;
			for (u32 i = 0; i < 10000; i++) {
				const auto placement =
					node_placement::resolvePosition(makeDiagonalHit(i), BS);
				checksum += placement.above.X + placement.above.Y +
					placement.above.Z;
			}
			return checksum;
		});
	};
}
