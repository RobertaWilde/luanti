#pragma once

#include <algorithm>
#include <atomic>
#include <chrono>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <functional>
#include <limits>
#include <memory>
#include <mutex>
#include <string>
#include <thread>
#include <unordered_map>
#include <utility>
#include <vector>

namespace drop_weight {

constexpr std::size_t kAbsoluteMaxEntries = 100000;
constexpr std::size_t kAbsoluteMaxStateBytes = 64ULL * 1024 * 1024;
constexpr std::size_t kAbsoluteMaxRegistryTables = 1024;
constexpr std::size_t kAbsoluteMaxKeyLength = 1024;
constexpr std::size_t kAbsoluteMaxRegistryStateBytes =
		256ULL * 1024 * 1024;
constexpr long double kDefaultMaxWeight =
		100'000'000'000'000'000'000.0L; // 1e20

enum class Error : std::uint8_t {
	Ok = 0,
	EmptyTable,
	NullInput,
	NoPositiveWeight,
	NegativeWeight,
	NonFiniteWeight,
	WeightTooLarge,
	EntryLimitExceeded,
	StateBudgetExceeded,
	SumOverflow,
	InvalidConfig,
	InvalidKey,
	CapacityExceeded,
	NotInitialized
};

inline const char *errorName(Error error) noexcept
{
	switch (error) {
	case Error::Ok:
		return "ok";
	case Error::EmptyTable:
		return "empty table";
	case Error::NullInput:
		return "null weight input";
	case Error::NoPositiveWeight:
		return "all weights are zero";
	case Error::NegativeWeight:
		return "negative weight";
	case Error::NonFiniteWeight:
		return "non-finite weight";
	case Error::WeightTooLarge:
		return "weight exceeds configured maximum";
	case Error::EntryLimitExceeded:
		return "entry count exceeds hard limit";
	case Error::StateBudgetExceeded:
		return "sampling state exceeds byte budget";
	case Error::SumOverflow:
		return "weight sum overflowed";
	case Error::InvalidConfig:
		return "invalid sampler configuration";
	case Error::InvalidKey:
		return "invalid registry key";
	case Error::CapacityExceeded:
		return "registry table capacity exceeded";
	case Error::NotInitialized:
		return "sampler is not initialized";
	}
	return "unknown error";
}

struct Config {
	std::size_t max_entries = 4096;
	std::size_t max_state_bytes = 256U * 1024U;
	long double max_weight = kDefaultMaxWeight;
};

struct Report {
	Error error = Error::Ok;
	std::size_t index = static_cast<std::size_t>(-1);
	const char *message = "";
};

struct SampleResult {
	std::size_t index = 0;
	Error error = Error::Ok;
	std::uint64_t bits = 0;

	constexpr bool ok() const noexcept
	{
		return error == Error::Ok;
	}
};

class FastRng {
public:
	FastRng() noexcept
	{
		std::uint64_t seed = static_cast<std::uint64_t>(
				std::chrono::steady_clock::now().time_since_epoch().count());
		seed ^= reinterpret_cast<std::uintptr_t>(this);
		seed ^= static_cast<std::uint64_t>(
				std::hash<std::thread::id>{}(std::this_thread::get_id()));
		seed += s_seed_counter.fetch_add(1, std::memory_order_relaxed)
				* 0x9e3779b97f4a7c15ULL;
		m_state = mix(seed);
	}

	explicit FastRng(std::uint64_t seed) noexcept : m_state(mix(seed)) {}

	std::uint64_t next_u64() noexcept
	{
		return mix(m_state);
	}

private:
	static std::uint64_t mix(std::uint64_t &state) noexcept
	{
		std::uint64_t value = (state += 0x9e3779b97f4a7c15ULL);
		value = (value ^ (value >> 30)) * 0xbf58476d1ce4e5b9ULL;
		value = (value ^ (value >> 27)) * 0x94d049bb133111ebULL;
		return value ^ (value >> 31);
	}

	static std::atomic<std::uint64_t> s_seed_counter;
	std::uint64_t m_state;
};

inline std::atomic<std::uint64_t> FastRng::s_seed_counter{0};

class WeightedSampler {
private:
	struct Slot {
		std::uint64_t accept_fixed = 0;
		std::uint32_t alias = 0;
		std::uint32_t reserved = 0;
	};

public:
	WeightedSampler() noexcept = default;

	template <class Weight>
	static std::shared_ptr<WeightedSampler> create(
			const Weight *weights, std::size_t count,
			const Config &config = Config(), Report *report = nullptr)
	{
		try {
			if (weights == nullptr && count != 0) {
				return reject(report, Error::NullInput, 0,
						"weight pointer is null");
			}
			if (count == 0) {
				return reject(report, Error::EmptyTable, 0,
						"drop table has no entries");
			}
			if (!validateConfig(config, report))
				return nullptr;
			if (count > config.max_entries || count > kAbsoluteMaxEntries) {
				return reject(report, Error::EntryLimitExceeded, count - 1,
						"entry count exceeds the configured hard cap");
			}

			const std::size_t state_bytes =
					count * (sizeof(Slot) + sizeof(double));
			if (state_bytes > config.max_state_bytes ||
					state_bytes > kAbsoluteMaxStateBytes) {
				return reject(report, Error::StateBudgetExceeded, count - 1,
						"alias state exceeds the byte budget");
			}

			std::vector<long double> scaled(count);
			long double maximum = 0.0L;
			for (std::size_t i = 0; i < count; ++i) {
				const long double weight = static_cast<long double>(weights[i]);
				if (!std::isfinite(weight)) {
					return reject(report, Error::NonFiniteWeight, i,
							"weight is NaN or infinite");
				}
				if (weight < 0.0L) {
					return reject(report, Error::NegativeWeight, i,
							"weight is negative");
				}
				if (weight > config.max_weight) {
					return reject(report, Error::WeightTooLarge, i,
							"weight exceeds max_weight");
				}
				if (weight > maximum)
					maximum = weight;
				scaled[i] = weight;
			}

			if (maximum == 0.0L) {
				return reject(report, Error::NoPositiveWeight, 0,
						"at least one positive weight is required");
			}

			long double sum = 0.0L;
			long double compensation = 0.0L;
			for (std::size_t i = 0; i < count; ++i) {
				scaled[i] /= maximum;
				const long double adjusted = scaled[i] - compensation;
				const long double next_sum = sum + adjusted;
				compensation = (next_sum - sum) - adjusted;
				sum = next_sum;
			}
			if (!std::isfinite(sum) || sum <= 0.0L) {
				return reject(report, Error::SumOverflow, 0,
						"normalized weight sum is invalid");
			}

			for (std::size_t i = 0; i < count; ++i)
				scaled[i] = scaled[i] / sum * static_cast<long double>(count);

			auto sampler = std::make_shared<WeightedSampler>();
			sampler->m_slots.resize(count);
			sampler->m_probabilities.resize(count);
			buildAliasTable(*sampler, scaled);
			sampler->m_valid = true;
			return sampler;
		} catch (const std::bad_alloc &) {
			return reject(report, Error::StateBudgetExceeded, 0,
					"failed to allocate bounded sampler state");
		} catch (const std::exception &exception) {
			(void)exception;
			return reject(report, Error::InvalidConfig, 0,
					"sampler construction failed");
		}
	}

	SampleResult sampleFromBits(std::uint64_t bits) const noexcept
	{
		if (!m_valid || m_slots.empty())
			return SampleResult{0, Error::NotInitialized, bits};

		const std::size_t count = m_slots.size();
		if (count <= kDirectScanThreshold)
			return sampleDirectLinear(bits, count);

		std::size_t slot_index = 0;
		std::uint64_t fraction = 0;

#if defined(__SIZEOF_INT128__)
		using UInt128 = __uint128_t;
		const UInt128 product =
				static_cast<UInt128>(bits) * static_cast<UInt128>(count);
		slot_index = static_cast<std::size_t>(product >> 64);
		fraction = static_cast<std::uint64_t>(product);
#else
		const double unit = static_cast<double>(bits >> 11) *
				(1.0 / 9007199254740992.0);
		const double position = unit * static_cast<double>(count);
		slot_index = static_cast<std::size_t>(
				std::min(position, static_cast<double>(count) - 1.0));
		const double local = position - static_cast<double>(slot_index);
		fraction = static_cast<std::uint64_t>(
				std::min(1.0, local) * 18446744073709551616.0);
#endif

		if (slot_index >= count)
			slot_index = count - 1;

		const Slot &slot = m_slots[slot_index];
		const std::size_t chosen =
				(fraction < slot.accept_fixed) ? slot_index : slot.alias;
		return SampleResult{chosen, Error::Ok, bits};
	}

	static constexpr std::size_t stateSlotSize() noexcept
	{
		return sizeof(Slot);
	}

	static constexpr std::size_t stateEntrySize() noexcept
	{
		return sizeof(Slot) + sizeof(double);
	}

	SampleResult sample() const
	{
		thread_local FastRng rng;
		return sampleFromBits(rng.next_u64());
	}

	template <class Rng>
	SampleResult sample(Rng &rng) const
	{
		return sampleFromBits(rng.next_u64());
	}

	template <class Rng>
	SampleResult sampleU32Rng(Rng &rng) const
	{
		const std::uint64_t low = static_cast<std::uint32_t>(rng.next());
		const std::uint64_t high = static_cast<std::uint32_t>(rng.next());
		return sampleFromBits(low | (high << 32));
	}

	bool valid() const noexcept
	{
		return m_valid;
	}

	std::size_t size() const noexcept
	{
		return m_slots.size();
	}

	std::size_t stateBytes() const noexcept
	{
		return m_slots.size() * sizeof(Slot) +
				m_probabilities.size() * sizeof(double);
	}

	double probabilityAt(std::size_t index) const noexcept
	{
		if (index >= m_probabilities.size())
			return 0.0;
		return m_probabilities[index];
	}

private:
	static constexpr std::size_t kDirectScanThreshold = 2;

	SampleResult sampleDirectLinear(std::uint64_t bits,
			std::size_t count) const noexcept
	{
		const double unit =
				(static_cast<double>(bits >> 11) + 0.5) *
				(1.0 / 9007199254740992.0);
		double cumulative = 0.0;
		for (std::size_t i = 0; i < count; ++i) {
			cumulative += m_probabilities[i];
			if (unit <= cumulative)
				return SampleResult{i, Error::Ok, bits};
		}
		const std::size_t fallback = m_slots[count - 1].alias;
		return SampleResult{fallback < count ? fallback : count - 1,
				Error::Ok, bits};
	}

	static std::shared_ptr<WeightedSampler> reject(
			Report *report, Error error, std::size_t index,
			const char *message) noexcept
	{
		if (report != nullptr) {
			report->error = error;
			report->index = index;
			report->message = message;
		}
		return nullptr;
	}

	static bool validateConfig(const Config &config, Report *report)
	{
		if (config.max_entries == 0 ||
				config.max_entries > kAbsoluteMaxEntries) {
			reject(report, Error::InvalidConfig, 0,
					"max_entries must be between 1 and the absolute hard cap");
			return false;
		}
		if (config.max_state_bytes < sizeof(Slot) ||
				config.max_state_bytes > kAbsoluteMaxStateBytes) {
			reject(report, Error::InvalidConfig, 0,
					"max_state_bytes is outside the hard budget");
			return false;
		}
		if (!std::isfinite(config.max_weight) || config.max_weight <= 0.0L) {
			reject(report, Error::InvalidConfig, 0,
					"max_weight must be finite and positive");
			return false;
		}
		return true;
	}

	static std::uint64_t fixedThreshold(long double threshold) noexcept
	{
		const long double scale =
				static_cast<long double>(std::numeric_limits<std::uint64_t>::max()) +
				1.0L;
		long double scaled = threshold * scale;
		if (scaled <= 0.0L)
			return 0;
		if (scaled >= scale)
			return std::numeric_limits<std::uint64_t>::max();
		return static_cast<std::uint64_t>(std::floor(scaled + 0.5L));
	}

	static void buildAliasTable(WeightedSampler &sampler,
			std::vector<long double> &q)
	{
		const std::size_t count = q.size();
		std::vector<std::uint32_t> small;
		std::vector<std::uint32_t> large;
		small.reserve(count);
		large.reserve(count);

		for (std::uint32_t i = 0; i < count; ++i) {
			sampler.m_probabilities[i] =
					static_cast<double>(q[i] / static_cast<long double>(count));
			if (q[i] < 1.0L)
				small.push_back(i);
			else
				large.push_back(i);
		}

		while (!small.empty() && !large.empty()) {
			const std::uint32_t small_index = small.back();
			small.pop_back();
			const std::uint32_t large_index = large.back();
			large.pop_back();

			sampler.m_slots[small_index].accept_fixed =
					fixedThreshold(q[small_index]);
			sampler.m_slots[small_index].alias = large_index;

			q[large_index] = q[large_index] + q[small_index] - 1.0L;
			if (q[large_index] < 0.0L)
				q[large_index] = 0.0L;
			if (q[large_index] < 1.0L)
				small.push_back(large_index);
			else
				large.push_back(large_index);
		}

		for (std::uint32_t index : small) {
			sampler.m_slots[index].accept_fixed = fixedThreshold(q[index]);
			sampler.m_slots[index].alias = index;
		}
		for (std::uint32_t index : large) {
			sampler.m_slots[index].accept_fixed =
					std::numeric_limits<std::uint64_t>::max();
			sampler.m_slots[index].alias = index;
		}
	}

	std::vector<Slot> m_slots;
	std::vector<double> m_probabilities;
	bool m_valid = false;
};

struct PublishResult {
	bool accepted = false;
	Error error = Error::NotInitialized;
	std::uint64_t updates = 0;
	std::uint64_t rejections = 0;
};

class HotWeightedTable {
public:
	HotWeightedTable() = default;

	explicit HotWeightedTable(
			std::shared_ptr<const WeightedSampler> initial) noexcept
		: m_current(std::move(initial))
	{
		m_last_error.store(m_current ? Error::Ok : Error::NotInitialized,
				std::memory_order_relaxed);
	}

	template <class Weight>
	PublishResult update(const Weight *weights, std::size_t count,
			const Config &config = Config(), Report *report = nullptr)
	{
		Report internal_report;
		Report *effective_report = report != nullptr ? report : &internal_report;
		auto next = WeightedSampler::create(
				weights, count, config, effective_report);
		if (!next) {
			const Error error = effective_report->error;
			recordRejection(error);
			return PublishResult{false, error, updates(), rejections()};
		}
		return publish(std::move(next));
	}

	PublishResult publish(std::shared_ptr<const WeightedSampler> next)
	{
		if (!next) {
			recordRejection(Error::NotInitialized);
			return PublishResult{false, Error::NotInitialized, updates(),
					rejections()};
		}
		std::atomic_store_explicit(&m_current, std::move(next),
				std::memory_order_release);
		m_updates.fetch_add(1, std::memory_order_relaxed);
		m_last_error.store(Error::Ok, std::memory_order_relaxed);
		return PublishResult{true, Error::Ok, updates(), rejections()};
	}

	SampleResult sample() const
	{
		auto current = loadCurrent();
		if (!current)
			return SampleResult{0, Error::NotInitialized, 0};
		return current->sample();
	}

	SampleResult sampleFromBits(std::uint64_t bits) const
	{
		auto current = loadCurrent();
		if (!current)
			return SampleResult{0, Error::NotInitialized, bits};
		return current->sampleFromBits(bits);
	}

	std::shared_ptr<const WeightedSampler> snapshot() const
	{
		return loadCurrent();
	}

	std::uint64_t updates() const noexcept
	{
		return m_updates.load(std::memory_order_relaxed);
	}

	std::uint64_t rejections() const noexcept
	{
		return m_rejections.load(std::memory_order_relaxed);
	}

	Error lastError() const noexcept
	{
		return m_last_error.load(std::memory_order_relaxed);
	}

private:
	std::shared_ptr<const WeightedSampler> loadCurrent() const
	{
		return std::atomic_load_explicit(&m_current,
				std::memory_order_acquire);
	}

	void recordRejection(Error error) noexcept
	{
		m_rejections.fetch_add(1, std::memory_order_relaxed);
		m_last_error.store(error, std::memory_order_relaxed);
	}

	std::shared_ptr<const WeightedSampler> m_current;
	mutable std::atomic<std::uint64_t> m_updates{0};
	mutable std::atomic<std::uint64_t> m_rejections{0};
	mutable std::atomic<Error> m_last_error{Error::NotInitialized};
};

struct RegistryConfig {
	std::size_t max_tables = 64;
	std::size_t max_key_length = 128;
	std::size_t max_total_state_bytes = 16U * 1024U * 1024U;
};

class BoundedWeightedTableRegistry {
public:
	explicit BoundedWeightedTableRegistry(
			RegistryConfig config = RegistryConfig())
		: m_config(normalizeRegistryConfig(config))
	{
	}

	template <class Weight>
	PublishResult publish(const std::string &key, const Weight *weights,
			std::size_t count, const Config &sampler_config = Config(),
			Report *report = nullptr)
	{
		if (key.empty() || key.size() > m_config.max_key_length) {
			if (report != nullptr) {
				report->error = Error::InvalidKey;
				report->index = 0;
				report->message = "registry key is empty or too long";
			}
			return PublishResult{false, Error::InvalidKey};
		}

		auto next = WeightedSampler::create(
				weights, count, sampler_config, report);
		if (!next)
			return PublishResult{false,
					report ? report->error : Error::InvalidConfig};

		std::lock_guard<std::mutex> lock(m_mutex);
		auto existing = m_tables.find(key);
		if (existing != m_tables.end())
		{
			const auto old_snapshot = existing->second->snapshot();
			const std::size_t old_bytes = old_snapshot
					? old_snapshot->stateBytes()
					: 0;
			const std::size_t new_bytes = next->stateBytes();
			if (m_total_state_bytes - old_bytes + new_bytes >
					m_config.max_total_state_bytes) {
				if (report != nullptr) {
					report->error = Error::StateBudgetExceeded;
					report->index = 0;
					report->message = "registry state byte budget reached";
				}
				return PublishResult{false, Error::StateBudgetExceeded};
			}
			const PublishResult result =
					existing->second->publish(std::move(next));
			if (result.accepted)
				m_total_state_bytes =
						m_total_state_bytes - old_bytes + new_bytes;
			return result;
		}

		if (m_tables.size() >= m_config.max_tables) {
			if (report != nullptr) {
				report->error = Error::CapacityExceeded;
				report->index = 0;
				report->message = "registry table count hard cap reached";
			}
			return PublishResult{false, Error::CapacityExceeded};
		}

		const std::size_t new_bytes = next->stateBytes();
		if (m_total_state_bytes + new_bytes >
				m_config.max_total_state_bytes) {
			if (report != nullptr) {
				report->error = Error::StateBudgetExceeded;
				report->index = 0;
				report->message = "registry state byte budget reached";
			}
			return PublishResult{false, Error::StateBudgetExceeded};
		}

		auto table = std::make_shared<HotWeightedTable>(std::move(next));
		m_tables.emplace(key, table);
		m_total_state_bytes += new_bytes;
		return PublishResult{true, Error::Ok, 1, 0};
	}

	std::shared_ptr<HotWeightedTable> table(const std::string &key) const
	{
		std::lock_guard<std::mutex> lock(m_mutex);
		auto found = m_tables.find(key);
		return found == m_tables.end() ? nullptr : found->second;
	}

	std::size_t size() const
	{
		std::lock_guard<std::mutex> lock(m_mutex);
		return m_tables.size();
	}

	bool erase(const std::string &key)
	{
		std::lock_guard<std::mutex> lock(m_mutex);
		auto found = m_tables.find(key);
		if (found == m_tables.end())
			return false;
		const auto snapshot = found->second->snapshot();
		if (snapshot)
			m_total_state_bytes -= snapshot->stateBytes();
		m_tables.erase(found);
		return true;
	}

private:
	static RegistryConfig normalizeRegistryConfig(RegistryConfig config)
	{
		config.max_tables = std::clamp(config.max_tables, std::size_t{1},
				kAbsoluteMaxRegistryTables);
		config.max_key_length = std::clamp(config.max_key_length,
				std::size_t{1}, kAbsoluteMaxKeyLength);
		config.max_total_state_bytes = std::clamp(
				config.max_total_state_bytes, std::size_t{1},
				kAbsoluteMaxRegistryStateBytes);
		return config;
	}

	RegistryConfig m_config;
	mutable std::mutex m_mutex;
	std::unordered_map<std::string, std::shared_ptr<HotWeightedTable>>
			m_tables;
	std::size_t m_total_state_bytes = 0;
};

} // namespace drop_weight
