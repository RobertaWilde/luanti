#include "../../src/util/weighted_sampler.h"

#include <algorithm>
#include <chrono>
#include <cstdint>
#include <iostream>
#include <numeric>
#include <vector>

using drop_weight::FastRng;
using drop_weight::WeightedSampler;

namespace {

class ClassicCumulativeSampler {
public:
	explicit ClassicCumulativeSampler(std::vector<double> weights)
		: m_weights(std::move(weights))
	{
		for (double weight : m_weights)
			m_total += weight;
	}

	std::size_t sample(std::uint64_t bits) const
	{
		const double unit = static_cast<double>(bits >> 11) *
				(1.0 / 9007199254740992.0);
		double target = unit * m_total;
		double cumulative = 0.0;
		for (std::size_t i = 0; i < m_weights.size(); ++i) {
			cumulative += m_weights[i];
			if (target <= cumulative)
				return i;
		}
		return m_weights.size() - 1;
	}

private:
	std::vector<double> m_weights;
	double m_total = 0.0;
};

template <class SampleFunction>
double measureNanosecondsPerSample(
		std::uint64_t iterations, std::uint64_t seed, SampleFunction sample)
{
	FastRng rng(seed);
	std::uint64_t checksum = 0;
	const auto start = std::chrono::steady_clock::now();
	for (std::uint64_t i = 0; i < iterations; ++i) {
		const std::uint64_t bits = rng.next_u64();
		checksum += sample(bits);
	}
	const auto end = std::chrono::steady_clock::now();
	const double elapsed_ns = static_cast<double>(
			std::chrono::duration_cast<std::chrono::nanoseconds>(end - start)
					.count());
	if (checksum == UINT64_MAX)
		std::cerr << "unexpected checksum\n";
	return elapsed_ns / static_cast<double>(iterations);
}

double median(std::vector<double> values)
{
	std::sort(values.begin(), values.end());
	return values[values.size() / 2];
}

std::vector<double> makeWeights(std::size_t count)
{
	std::vector<double> weights(count);
	for (std::size_t i = 0; i < count; ++i)
		weights[i] = static_cast<double>((i * 37U + 11U) % 100U + 1U);
	return weights;
}

} // namespace

int main()
{
	constexpr std::uint64_t iterations = 5'000'000;
	constexpr int rounds = 5;
	const std::size_t sizes[] = {2, 4, 8, 16, 32, 64, 128};

	std::cout << "weighted sampler overhead benchmark\n";
	std::cout << "iterations_per_round=" << iterations
			<< " rounds=" << rounds << '\n';
	std::cout << "entries classic_ns new_ns ratio(new/classic)\n";

	bool within_budget = true;
	double worst_ratio = 0.0;

	for (std::size_t count : sizes) {
		std::vector<double> weights = makeWeights(count);
		ClassicCumulativeSampler classic(weights);
		auto sampler = WeightedSampler::create(weights.data(), weights.size());
		if (!sampler) {
			std::cerr << "failed to create sampler for " << count << '\n';
			return 2;
		}

		measureNanosecondsPerSample(1'000'000, 0xabcdef,
				[&](std::uint64_t bits) { return classic.sample(bits); });
		measureNanosecondsPerSample(1'000'000, 0xabcdef,
				[&](std::uint64_t bits) {
					return sampler->sampleFromBits(bits).index;
				});

		std::vector<double> classic_times;
		std::vector<double> new_times;
		std::vector<double> ratios;
		classic_times.reserve(rounds);
		new_times.reserve(rounds);
		ratios.reserve(rounds);

		for (int round = 0; round < rounds; ++round) {
			const std::uint64_t seed = 0x1000ULL +
					static_cast<std::uint64_t>(count) * 0x10000ULL +
					static_cast<std::uint64_t>(round);
			const double classic_ns =
					measureNanosecondsPerSample(iterations, seed,
							[&](std::uint64_t bits) {
								return classic.sample(bits);
							});
			const double new_ns = measureNanosecondsPerSample(iterations, seed,
					[&](std::uint64_t bits) {
						return sampler->sampleFromBits(bits).index;
					});
			classic_times.push_back(classic_ns);
			new_times.push_back(new_ns);
			ratios.push_back(new_ns / classic_ns);
		}

		const double classic_median = median(classic_times);
		const double new_median = median(new_times);
		const double ratio = median(ratios);
		worst_ratio = std::max(worst_ratio, ratio);
		const bool passed = ratio <= 1.05;
		within_budget = within_budget && passed;
		std::cout << count << ' ' << classic_median << ' ' << new_median << ' '
				<< ratio << ' ' << (passed ? "PASS" : "FAIL") << '\n';
	}

	std::cout << "worst_median_ratio=" << worst_ratio << '\n';
	std::cout << (within_budget ? "BENCHMARK_BUDGET_PASS"
										 : "BENCHMARK_BUDGET_FAIL")
			<< '\n';
	return within_budget ? 0 : 1;
}
