#include "../../src/util/weighted_sampler.h"

#include <algorithm>
#include <atomic>
#include <array>
#include <chrono>
#include <cmath>
#include <cstdint>
#include <iostream>
#include <numeric>
#include <string>
#include <thread>
#include <vector>

using drop_weight::BoundedWeightedTableRegistry;
using drop_weight::Config;
using drop_weight::Error;
using drop_weight::FastRng;
using drop_weight::HotWeightedTable;
using drop_weight::PublishResult;
using drop_weight::RegistryConfig;
using drop_weight::Report;
using drop_weight::SampleResult;
using drop_weight::WeightedSampler;

namespace {

int g_failures = 0;
int g_checks = 0;

void check(bool condition, const char *expression, const char *file, int line)
{
	++g_checks;
	if (!condition) {
		++g_failures;
		std::cerr << "FAIL " << file << ':' << line << " CHECK("
				<< expression << ")\n";
	}
}

#define CHECK(condition) \
	check(static_cast<bool>(condition), #condition, __FILE__, __LINE__)

std::vector<std::uint64_t> countSamples(
		const WeightedSampler &sampler, std::uint64_t iterations,
		std::uint64_t seed)
{
	FastRng rng(seed);
	std::vector<std::uint64_t> counts(sampler.size(), 0);
	for (std::uint64_t i = 0; i < iterations; ++i) {
		const SampleResult result = sampler.sample(rng);
		if (!result.ok()) {
			std::cerr << "unexpected sample error: "
					<< drop_weight::errorName(result.error) << '\n';
			++g_failures;
			break;
		}
		++counts[result.index];
	}
	return counts;
}

double chiSquare(const std::vector<std::uint64_t> &counts,
		const std::vector<long double> &expected_probability)
{
	const std::uint64_t total = std::accumulate(
			counts.begin(), counts.end(), std::uint64_t{0});
	double statistic = 0.0;
	for (std::size_t i = 0; i < counts.size(); ++i) {
		const double expected =
				static_cast<double>(total) *
				static_cast<double>(expected_probability[i]);
		if (expected == 0.0) {
			if (counts[i] != 0)
				statistic += std::numeric_limits<double>::infinity();
			continue;
		}
		const double difference = static_cast<double>(counts[i]) - expected;
		statistic += difference * difference / expected;
	}
	return statistic;
}

double chiSquareCritical(std::size_t degrees_of_freedom)
{
	static const double critical_0_001[] = {
		0.0, 10.828, 13.816, 16.266, 18.467, 20.515,
		22.458, 24.322, 26.125, 27.877, 29.588, 31.264,
		32.909, 34.528, 36.123, 37.697};
	if (degrees_of_freedom < std::size(critical_0_001))
		return critical_0_001[degrees_of_freedom];
	return static_cast<double>(degrees_of_freedom) +
			4.0 * std::sqrt(2.0 * static_cast<double>(degrees_of_freedom));
}

bool checkDistribution(const std::string &name,
		const std::vector<std::uint64_t> &counts,
		const std::vector<long double> &expected, std::uint64_t iterations,
		double max_chi_square = -1.0)
{
	const double statistic = chiSquare(counts, expected);
	const double critical = max_chi_square >= 0.0
			? max_chi_square
			: chiSquareCritical(counts.size() - 1);
	const bool passed = statistic < critical;
	std::cout << "[distribution] " << name << " iterations=" << iterations
			<< " chi2=" << statistic << " critical=" << critical
			<< " counts=[";
	for (std::size_t i = 0; i < counts.size(); ++i) {
		if (i)
			std::cout << ',';
		std::cout << counts[i];
	}
	std::cout << "] " << (passed ? "PASS" : "FAIL") << '\n';
	if (!passed)
		++g_failures;
	return passed;
}

void testFourTableClasses()
{
	std::cout << "\n== four distribution classes ==\n";

	const std::vector<double> uniform_weights(8, 1.0);
	auto uniform = WeightedSampler::create(
			uniform_weights.data(), uniform_weights.size());
	CHECK(uniform);
	if (uniform) {
		const auto counts = countSamples(*uniform, 1'000'000, 0x1111);
		checkDistribution("uniform", counts,
				std::vector<long double>(8, 1.0L / 8.0L), 1'000'000);
	}

	const std::vector<double> skewed_weights = {1.0, 1.0, 998.0};
	const std::vector<long double> skewed_expected = {
		0.001L, 0.001L, 0.998L};
	auto skewed = WeightedSampler::create(
			skewed_weights.data(), skewed_weights.size());
	CHECK(skewed);
	if (skewed) {
		const auto counts = countSamples(*skewed, 2'000'000, 0x2222);
		checkDistribution("extreme-skew", counts, skewed_expected, 2'000'000);
	}

	const std::vector<double> zero_weights = {0.0, 2.0, 0.0, 8.0, 0.0};
	const std::vector<long double> zero_expected = {
		0.0L, 0.2L, 0.0L, 0.8L, 0.0L};
	auto zero = WeightedSampler::create(
			zero_weights.data(), zero_weights.size());
	CHECK(zero);
	if (zero) {
		const auto counts = countSamples(*zero, 1'000'000, 0x3333);
		checkDistribution("zero-weights", counts, zero_expected, 1'000'000);
		CHECK(counts[0] == 0);
		CHECK(counts[2] == 0);
		CHECK(counts[4] == 0);
		const SampleResult zero_edge = zero->sampleFromBits(0);
		CHECK(zero_edge.ok());
		CHECK(zero_edge.index == 1 || zero_edge.index == 3);
	}

	const std::vector<std::uint64_t> overflow_integer_weights = {
		std::numeric_limits<std::uint64_t>::max(),
		std::numeric_limits<std::uint64_t>::max()};
	Config overflow_config;
	overflow_config.max_weight = 1.0e20L;
	auto overflow_integer = WeightedSampler::create(
			overflow_integer_weights.data(), overflow_integer_weights.size(),
			overflow_config);
	CHECK(overflow_integer);
	if (overflow_integer) {
		const auto counts = countSamples(*overflow_integer, 1'000'000, 0x4444);
		checkDistribution("integer-sum-overflow", counts,
				{0.5L, 0.5L}, 1'000'000);
	}

	const std::vector<double> double_overflow_weights = {
			std::numeric_limits<double>::max(),
			std::numeric_limits<double>::max(),
			std::numeric_limits<double>::max()};
	Config double_overflow_config;
	double_overflow_config.max_weight =
			std::numeric_limits<long double>::max();
	auto double_overflow = WeightedSampler::create(
			double_overflow_weights.data(), double_overflow_weights.size(),
			double_overflow_config);
	CHECK(double_overflow);
	if (double_overflow) {
		const auto counts = countSamples(*double_overflow, 600'000, 0x5555);
		checkDistribution("double-sum-overflow", counts,
				std::vector<long double>(3, 1.0L / 3.0L), 600'000);
	}

	std::vector<double> alias_weights(32);
	std::vector<long double> alias_expected(32);
	double alias_sum = 0.0;
	for (std::size_t i = 0; i < alias_weights.size(); ++i) {
		alias_weights[i] = static_cast<double>((i * 37U + 11U) % 100U + 1U);
		alias_sum += alias_weights[i];
	}
	for (std::size_t i = 0; i < alias_weights.size(); ++i)
		alias_expected[i] = static_cast<long double>(alias_weights[i]) /
				static_cast<long double>(alias_sum);
	auto alias_table = WeightedSampler::create(
			alias_weights.data(), alias_weights.size());
	CHECK(alias_table);
	if (alias_table) {
		CHECK(alias_table->size() == 32);
		const auto counts = countSamples(*alias_table, 2'000'000, 0x7777);
		checkDistribution("alias-path-n32", counts, alias_expected, 2'000'000);
	}

	std::vector<double> alias_zero_weights(32, 0.0);
	std::vector<long double> alias_zero_expected(32, 0.0L);
	double alias_zero_sum = 0.0;
	for (std::size_t i = 1; i < alias_zero_weights.size(); i += 2) {
		alias_zero_weights[i] = static_cast<double>(i + 1);
		alias_zero_sum += alias_zero_weights[i];
	}
	for (std::size_t i = 1; i < alias_zero_weights.size(); i += 2)
		alias_zero_expected[i] =
				static_cast<long double>(alias_zero_weights[i]) /
				static_cast<long double>(alias_zero_sum);
	auto alias_zero_table = WeightedSampler::create(
			alias_zero_weights.data(), alias_zero_weights.size());
	CHECK(alias_zero_table);
	if (alias_zero_table) {
		const auto counts = countSamples(*alias_zero_table, 2'000'000, 0x7888);
		checkDistribution("alias-zero-n32", counts, alias_zero_expected,
				2'000'000);
		for (std::size_t i = 0; i < alias_zero_weights.size(); i += 2)
			CHECK(counts[i] == 0);
		for (std::uint64_t bits = 0; bits < 200000; ++bits) {
			const SampleResult result = alias_zero_table->sampleFromBits(
					bits * 0x9e3779b97f4a7c15ULL + 1ULL);
			CHECK(result.ok());
			CHECK(result.index % 2 == 1);
		}
	}
}

void expectRejected(const std::vector<double> &weights, Error expected,
		const Config &config = Config(), const char *name = "")
{
	Report report;
	auto sampler = WeightedSampler::create(
			weights.data(), weights.size(), config, &report);
	CHECK(!sampler);
	CHECK(report.error == expected);
	if (report.error != expected) {
		std::cerr << "rejection mismatch for " << name
				<< ": expected " << drop_weight::errorName(expected)
				<< ", got " << drop_weight::errorName(report.error) << '\n';
		++g_failures;
	}
}

void testValidationAndBoundedState()
{
	std::cout << "\n== validation and hard caps ==\n";

	Report null_report;
	CHECK(!WeightedSampler::create<double>(
			nullptr, 1, Config(), &null_report));
	CHECK(null_report.error == Error::NullInput);

	const std::vector<double> empty;
	expectRejected(empty, Error::EmptyTable, Config(), "empty");

	const std::vector<double> all_zero = {0.0, -0.0, 0.0};
	expectRejected(all_zero, Error::NoPositiveWeight, Config(), "all-zero");

	expectRejected({1.0, -2.0}, Error::NegativeWeight, Config(), "negative");
	expectRejected({1.0, std::nan("")}, Error::NonFiniteWeight,
			Config(), "nan");
	expectRejected({1.0, std::numeric_limits<double>::infinity()},
			Error::NonFiniteWeight, Config(), "infinity");
	expectRejected({1.0, 1.0e100}, Error::WeightTooLarge,
			Config(), "oversized");

	Config entry_cap;
	entry_cap.max_entries = 2;
	expectRejected({1.0, 2.0, 3.0}, Error::EntryLimitExceeded,
			entry_cap, "entry cap");

	Config state_cap;
	state_cap.max_entries = 16;
	state_cap.max_state_bytes = 24;
	expectRejected({1.0, 2.0}, Error::StateBudgetExceeded,
			state_cap, "state budget");

	Config bad_entries;
	bad_entries.max_entries = 0;
	expectRejected({1.0}, Error::InvalidConfig, bad_entries, "bad config");

	Config bad_weight_cap;
	bad_weight_cap.max_weight = 0.0L;
	expectRejected({1.0}, Error::InvalidConfig, bad_weight_cap,
			"bad weight config");

	constexpr std::size_t capped_entries = 128;
	Config capped_config;
	capped_config.max_entries = capped_entries;
	capped_config.max_state_bytes =
			capped_entries * WeightedSampler::stateEntrySize();
	std::vector<double> capped_weights(capped_entries, 1.0);
	auto capped = WeightedSampler::create(
			capped_weights.data(), capped_weights.size(), capped_config);
	CHECK(capped);
	if (capped) {
		CHECK(capped->size() == capped_entries);
		CHECK(capped->stateBytes() ==
				capped_entries * WeightedSampler::stateEntrySize());
		CHECK(capped->stateBytes() <= capped_config.max_state_bytes);
	}

	std::vector<double> mutable_table = {1.0, 2.0, 3.0, 4.0};
	auto snapshot = WeightedSampler::create(
			mutable_table.data(), mutable_table.size());
	CHECK(snapshot);
	if (snapshot) {
		const SampleResult first = snapshot->sampleFromBits(0x123456789abcdef0ULL);
		CHECK(first.ok());
		mutable_table.assign({-1.0, std::nan(""), 1.0e300, 0.0});
		mutable_table.clear();
		for (std::uint64_t bits = 0; bits < 10000; ++bits) {
			const SampleResult result = snapshot->sampleFromBits(bits *
					0x9e3779b97f4a7c15ULL);
			CHECK(result.ok());
			CHECK(result.index < snapshot->size());
		}
	}
}

void testHotUpdateAndRegistry()
{
	std::cout << "\n== hot update and registry ==\n";

	const std::vector<double> initial = {1.0, 2.0, 3.0, 4.0};
	auto initial_sampler = WeightedSampler::create(
			initial.data(), initial.size());
	CHECK(initial_sampler);
	HotWeightedTable hot(initial_sampler);

	const std::vector<double> invalid_update = {1.0, -5.0};
	Report invalid_report;
	const PublishResult rejected = hot.update(invalid_update.data(),
			invalid_update.size(), Config(), &invalid_report);
	CHECK(!rejected.accepted);
	CHECK(rejected.error == Error::NegativeWeight);
	CHECK(hot.rejections() == 1);
	CHECK(hot.lastError() == Error::NegativeWeight);
	CHECK(hot.snapshot() && hot.snapshot()->size() == 4);

	const std::vector<double> updated = {0.0, 1.0, 0.0, 3.0};
	const PublishResult accepted = hot.update(updated.data(), updated.size());
	CHECK(accepted.accepted);
	CHECK(hot.updates() == 1);
	const auto counts = countSamples(*hot.snapshot(), 300000, 0x6666);
	checkDistribution("hot-updated-zero-table", counts,
			{0.0L, 0.25L, 0.0L, 0.75L}, 300000);

	RegistryConfig registry_config;
	registry_config.max_tables = 2;
	BoundedWeightedTableRegistry registry(registry_config);
	const std::vector<double> table_a = {1.0, 1.0};
	const std::vector<double> table_b = {1.0, 9.0};
	Report report;
	CHECK(registry.publish("dirt", table_a.data(), table_a.size(),
			Config(), &report).accepted);
	CHECK(registry.publish("stone", table_b.data(), table_b.size(),
			Config(), &report).accepted);
	const PublishResult third = registry.publish("ore", table_a.data(),
			table_a.size(), Config(), &report);
	CHECK(!third.accepted);
	CHECK(third.error == Error::CapacityExceeded);
	CHECK(report.error == Error::CapacityExceeded);
	CHECK(registry.size() == 2);

	auto dirt = registry.table("dirt");
	CHECK(dirt);
	if (dirt) {
		const std::vector<double> bad = {1.0e100};
		const PublishResult bad_update = dirt->update(bad.data(), bad.size());
		CHECK(!bad_update.accepted);
		CHECK(dirt->rejections() == 1);
		CHECK(dirt->snapshot()->size() == 2);
	}
	CHECK(!registry.publish("", table_a.data(), table_a.size()).accepted);
	CHECK(registry.erase("dirt"));
	CHECK(registry.size() == 1);
	CHECK(!registry.erase("dirt"));

	RegistryConfig budget_config;
	budget_config.max_tables = 8;
	budget_config.max_total_state_bytes =
			2 * WeightedSampler::stateEntrySize();
	BoundedWeightedTableRegistry budget_registry(budget_config);
	const std::vector<double> one_weight = {1.0};
	CHECK(budget_registry.publish("a", one_weight.data(), one_weight.size())
			.accepted);
	CHECK(budget_registry.publish("b", one_weight.data(), one_weight.size())
			.accepted);
	Report budget_report;
	const PublishResult third_budget = budget_registry.publish("c",
			one_weight.data(), one_weight.size(), Config(), &budget_report);
	CHECK(!third_budget.accepted);
	CHECK(third_budget.error == Error::StateBudgetExceeded);
	CHECK(budget_report.error == Error::StateBudgetExceeded);
	CHECK(budget_registry.size() == 2);
	CHECK(budget_registry.erase("a"));
	CHECK(budget_registry.publish("c", one_weight.data(), one_weight.size())
			.accepted);
	CHECK(budget_registry.size() == 2);
}

void testConcurrentSampling()
{
	std::cout << "\n== concurrent sampling ==\n";

	const std::vector<double> weights = {1.0, 2.0, 3.0, 4.0};
	auto sampler = WeightedSampler::create(weights.data(), weights.size());
	CHECK(sampler);

	constexpr int thread_count = 16;
	constexpr std::uint64_t samples_per_thread = 100000;
	std::vector<std::thread> threads;
	std::vector<std::vector<std::uint64_t>> local_counts(
			thread_count, std::vector<std::uint64_t>(weights.size(), 0));
	threads.reserve(thread_count);

	const auto start = std::chrono::steady_clock::now();
	for (int thread = 0; thread < thread_count; ++thread) {
		threads.emplace_back([&, thread]() {
			FastRng rng(0x7000'0000ULL + static_cast<std::uint64_t>(thread) *
					0x1000003ULL);
			for (std::uint64_t i = 0; i < samples_per_thread; ++i) {
				const SampleResult result = sampler->sample(rng);
				if (result.ok())
					++local_counts[thread][result.index];
			}
		});
	}
	for (auto &thread : threads)
		thread.join();
	const auto elapsed = std::chrono::duration_cast<std::chrono::milliseconds>(
			std::chrono::steady_clock::now() - start).count();

	std::vector<std::uint64_t> total(weights.size(), 0);
	std::uint64_t total_samples = 0;
	for (const auto &counts : local_counts) {
		for (std::size_t i = 0; i < counts.size(); ++i)
			total[i] += counts[i];
		total_samples += std::accumulate(
				counts.begin(), counts.end(), std::uint64_t{0});
	}
	CHECK(total_samples == thread_count * samples_per_thread);
	std::cout << "[concurrency] 16 threads x " << samples_per_thread
			<< " samples in " << elapsed << " ms\n";
	checkDistribution("concurrent-stable-table", total,
			{0.1L, 0.2L, 0.3L, 0.4L}, total_samples);
}

void testThousandConcurrentCallers()
{
	std::cout << "\n== 1000 concurrent callers ==\n";

	const std::vector<double> weights = {1.0, 1.0, 1.0, 1.0};
	auto sampler = WeightedSampler::create(weights.data(), weights.size());
	CHECK(sampler);

	constexpr int caller_count = 1000;
	constexpr std::uint64_t samples_per_caller = 100;
	std::atomic<std::uint64_t> accepted{0};
	std::atomic<std::uint64_t> rejected{0};
	std::vector<std::thread> threads;
	threads.reserve(caller_count);

	for (int i = 0; i < caller_count; ++i) {
		threads.emplace_back([&]() {
			for (std::uint64_t j = 0; j < samples_per_caller; ++j) {
				const SampleResult result = sampler->sample();
				if (result.ok())
					accepted.fetch_add(1, std::memory_order_relaxed);
				else
					rejected.fetch_add(1, std::memory_order_relaxed);
			}
		});
	}
	for (auto &thread : threads)
		thread.join();

	CHECK(accepted.load() == caller_count * samples_per_caller);
	CHECK(rejected.load() == 0);
	std::cout << "[concurrency] 1000 callers completed "
			<< accepted.load() << " samples, 0 rejected\n";
}

void testConcurrentHotUpdates()
{
	std::cout << "\n== concurrent hot updates ==\n";

	const std::vector<double> good = {1.0, 1.0, 1.0, 1.0};
	auto initial = WeightedSampler::create(good.data(), good.size());
	HotWeightedTable hot(initial);

	std::atomic<bool> stop{false};
	std::atomic<std::uint64_t> reader_samples{0};
	std::atomic<std::uint64_t> reader_errors{0};
	constexpr int reader_count = 16;
	std::vector<std::thread> readers;
	readers.reserve(reader_count);

	for (int thread = 0; thread < reader_count; ++thread) {
		readers.emplace_back([&, thread]() {
			FastRng rng(0x8000'0000ULL + static_cast<std::uint64_t>(thread));
			while (!stop.load(std::memory_order_acquire)) {
				const SampleResult result =
						hot.sampleFromBits(rng.next_u64());
				if (result.ok())
					reader_samples.fetch_add(1, std::memory_order_relaxed);
				else
					reader_errors.fetch_add(1, std::memory_order_relaxed);
			}
		});
	}

	std::thread writer([&]() {
		std::vector<double> table;
		for (std::uint64_t update = 0; update < 10000; ++update) {
			if (update % 3 == 0)
				table = {1.0, 9.0};
			else if (update % 3 == 1)
				table = {0.0, 1.0, 0.0, 3.0};
			else
				table = {1.0, 1.0e100};
			hot.update(table.data(), table.size());
			std::this_thread::sleep_for(std::chrono::microseconds(20));
		}
	});
	writer.join();
	stop.store(true, std::memory_order_release);
	for (auto &reader : readers)
		reader.join();

	CHECK(reader_errors.load() == 0);
	CHECK(reader_samples.load() > 100000);
	CHECK(hot.updates() == 6667);
	CHECK(hot.rejections() == 3333);
	std::cout << "[hot-update] readers sampled "
			<< reader_samples.load() << " times with "
			<< reader_errors.load() << " errors; updates=" << hot.updates()
			<< " rejected=" << hot.rejections() << '\n';
}

} // namespace

int main()
{
	std::cout << "Weighted sampler verification\n";
	testFourTableClasses();
	testValidationAndBoundedState();
	testHotUpdateAndRegistry();
	testConcurrentSampling();
	testThousandConcurrentCallers();
	testConcurrentHotUpdates();

	std::cout << "\n" << g_checks << " checks, " << g_failures
			<< " failures\n";
	return g_failures == 0 ? 0 : 1;
}
