#include "catch.h"

#include "util/weighted_sampler.h"

#include <atomic>
#include <cmath>
#include <cstdint>
#include <numeric>
#include <thread>
#include <vector>

using drop_weight::Config;
using drop_weight::Error;
using drop_weight::FastRng;
using drop_weight::HotWeightedTable;
using drop_weight::PublishResult;
using drop_weight::Report;
using drop_weight::SampleResult;
using drop_weight::WeightedSampler;

namespace {

std::vector<std::size_t> countSamples(
		const WeightedSampler &sampler, std::uint64_t iterations,
		std::uint64_t seed)
{
	FastRng rng(seed);
	std::vector<std::size_t> counts(sampler.size(), 0);
	for (std::uint64_t i = 0; i < iterations; ++i) {
		const SampleResult result = sampler.sample(rng);
		REQUIRE(result.ok());
		++counts[result.index];
	}
	return counts;
}

double chiSquare(const std::vector<std::size_t> &counts,
		const std::vector<long double> &expected)
{
	const std::uint64_t total = std::accumulate(
			counts.begin(), counts.end(), std::size_t{0});
	double statistic = 0.0;
	for (std::size_t i = 0; i < counts.size(); ++i) {
		const double expected_count =
				static_cast<double>(total) *
				static_cast<double>(expected[i]);
		if (expected_count == 0.0) {
			REQUIRE(counts[i] == 0);
			continue;
		}
		const double difference = static_cast<double>(counts[i]) -
				expected_count;
		statistic += difference * difference / expected_count;
	}
	return statistic;
}

} // namespace

TEST_CASE("WeightedSampler distributions match configuration")
{
	SECTION("uniform")
	{
		const std::vector<double> weights(8, 1.0);
		auto sampler = WeightedSampler::create(weights.data(), weights.size());
		REQUIRE(sampler);
		const auto counts = countSamples(*sampler, 200000, 0x1111);
		REQUIRE(chiSquare(counts, std::vector<long double>(8, 1.0L / 8.0L))
				< 26.125);
	}

	SECTION("extremely skewed")
	{
		const std::vector<double> weights = {1.0, 1.0, 998.0};
		auto sampler = WeightedSampler::create(weights.data(), weights.size());
		REQUIRE(sampler);
		const auto counts = countSamples(*sampler, 1000000, 0x2222);
		REQUIRE(chiSquare(counts, {0.001L, 0.001L, 0.998L}) < 16.266);
		REQUIRE(counts[2] > 995000);
	}

	SECTION("zero weights")
	{
		const std::vector<double> weights = {0.0, 2.0, 0.0, 8.0, 0.0};
		auto sampler = WeightedSampler::create(weights.data(), weights.size());
		REQUIRE(sampler);
		const auto counts = countSamples(*sampler, 500000, 0x3333);
		REQUIRE(counts[0] == 0);
		REQUIRE(counts[2] == 0);
		REQUIRE(counts[4] == 0);
		REQUIRE(chiSquare(counts, {0.0L, 0.2L, 0.0L, 0.8L, 0.0L}) < 18.467);
	}

	SECTION("overflowing integer sum")
	{
		const std::vector<std::uint64_t> weights = {
				std::numeric_limits<std::uint64_t>::max(),
				std::numeric_limits<std::uint64_t>::max()};
		Config config;
		config.max_weight = 1.0e20L;
		auto sampler = WeightedSampler::create(
				weights.data(), weights.size(), config);
		REQUIRE(sampler);
		const auto counts = countSamples(*sampler, 400000, 0x4444);
		REQUIRE(chiSquare(counts, {0.5L, 0.5L}) < 10.828);
	}
}

TEST_CASE("WeightedSampler rejects invalid tables observably")
{
	Report report;
	REQUIRE_FALSE(WeightedSampler::create<double>(nullptr, 1, Config(),
			&report));
	REQUIRE(report.error == Error::NullInput);

	const std::vector<double> empty;
	REQUIRE_FALSE(WeightedSampler::create(empty.data(), empty.size(),
			Config(), &report));
	REQUIRE(report.error == Error::EmptyTable);

	const std::vector<double> all_zero = {0.0, 0.0};
	REQUIRE_FALSE(WeightedSampler::create(all_zero.data(), all_zero.size(),
			Config(), &report));
	REQUIRE(report.error == Error::NoPositiveWeight);

	const std::vector<double> negative = {1.0, -2.0};
	REQUIRE_FALSE(WeightedSampler::create(negative.data(), negative.size(),
			Config(), &report));
	REQUIRE(report.error == Error::NegativeWeight);

	const std::vector<double> non_finite = {1.0, std::nan("")};
	REQUIRE_FALSE(WeightedSampler::create(non_finite.data(), non_finite.size(),
			Config(), &report));
	REQUIRE(report.error == Error::NonFiniteWeight);

	const std::vector<double> oversized = {1.0, 1.0e100};
	REQUIRE_FALSE(WeightedSampler::create(oversized.data(), oversized.size(),
			Config(), &report));
	REQUIRE(report.error == Error::WeightTooLarge);

	Config entry_cap;
	entry_cap.max_entries = 2;
	const std::vector<double> too_many = {1.0, 2.0, 3.0};
	REQUIRE_FALSE(WeightedSampler::create(too_many.data(), too_many.size(),
			entry_cap, &report));
	REQUIRE(report.error == Error::EntryLimitExceeded);
}

TEST_CASE("HotWeightedTable rejects bad updates and samples concurrently")
{
	const std::vector<double> initial = {1.0, 2.0, 3.0, 4.0};
	auto initial_sampler = WeightedSampler::create(
			initial.data(), initial.size());
	REQUIRE(initial_sampler);
	HotWeightedTable hot(initial_sampler);

	Report report;
	const std::vector<double> bad = {1.0, -1.0};
	const PublishResult rejected = hot.update(
			bad.data(), bad.size(), Config(), &report);
	REQUIRE_FALSE(rejected.accepted);
	REQUIRE(rejected.error == Error::NegativeWeight);
	REQUIRE(hot.rejections() == 1);
	REQUIRE(hot.snapshot()->size() == 4);

	const std::vector<double> updated = {0.0, 1.0, 0.0, 3.0};
	REQUIRE(hot.update(updated.data(), updated.size()).accepted);
	REQUIRE(hot.updates() == 1);

	constexpr int thread_count = 8;
	constexpr std::uint64_t samples_per_thread = 20000;
	std::vector<std::thread> threads;
	std::vector<std::vector<std::size_t>> local_counts(
			thread_count, std::vector<std::size_t>(4, 0));
	for (int thread = 0; thread < thread_count; ++thread) {
		threads.emplace_back([&, thread]() {
			FastRng rng(0x9000ULL + static_cast<std::uint64_t>(thread));
			for (std::uint64_t i = 0; i < samples_per_thread; ++i) {
				const SampleResult result = hot.sampleFromBits(rng.next_u64());
				REQUIRE(result.ok());
				++local_counts[thread][result.index];
			}
		});
	}
	for (auto &thread : threads)
		thread.join();

	std::vector<std::size_t> total(4, 0);
	for (const auto &counts : local_counts) {
		for (std::size_t i = 0; i < counts.size(); ++i)
			total[i] += counts[i];
	}
	REQUIRE(chiSquare(total, {0.0L, 0.25L, 0.0L, 0.75L}) < 16.266);
	REQUIRE(total[0] == 0);
	REQUIRE(total[2] == 0);
}
