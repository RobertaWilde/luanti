#pragma once

#include "irr_v3d.h"

#include <cstddef>
#include <cstdint>
#include <limits>
#include <unordered_map>
#include <vector>

enum class ChunkLoadState : std::uint8_t
{
	Queued = 0,
	Loading = 1,
	Loaded = 2,
	Failed = 3,
};

// All coordinates and velocities in this structure use block units.
// One block is MAP_BLOCKSIZE nodes and the engine's BS scaling is applied
// by the integration layer before constructing the context.
struct ChunkLoadContext
{
	v3f player_position = v3f(0.0f, 0.0f, 0.0f);
	v3f camera_position = v3f(0.0f, 0.0f, 0.0f);
	v3f velocity = v3f(0.0f, 0.0f, 0.0f); // blocks per second
	v3f view_direction = v3f(0.0f, 0.0f, 1.0f);
	v3f gravity = v3f(0.0f, -0.613f, 0.0f); // blocks per second squared

	float prediction_horizon = 2.0f;
	float max_distance = 16.0f;

	u64 now_us = 0;
	bool grounded = false;
};

struct ChunkLoadEntry
{
	v3s16 chunk_pos{};
	float sort_key = 0.0f; // Lower value means higher loading priority.
	ChunkLoadState load_state = ChunkLoadState::Queued;
	u64 last_access_us = 0;
	u64 protected_until_us = 0;

	float predicted_distance = std::numeric_limits<float>::infinity();
	float predicted_eta_seconds = std::numeric_limits<float>::infinity();
};

/*
 * Maintains the chunk scheduling table:
 *
 *     chunk position -> { sort key, load state, last access, ... }
 *
 * updateAndSort() recomputes all keys for the current velocity, camera and
 * fall prediction and sorts a pointer order vector once per frame.
 */
class ChunkLoadScheduler
{
public:
	static constexpr u64 RECENT_ACCESS_PROTECTION_US = 8'000'000;
	static constexpr u64 LOADING_PROTECTION_US = 1'000'000;
	static constexpr u64 PREDICTION_PROTECTION_US = 2'000'000;
	static constexpr float PREDICTION_MATCH_RADIUS_BLOCKS = 2.0f;
	static constexpr int TRAJECTORY_SAMPLE_COUNT = 12;

	explicit ChunkLoadScheduler(std::size_t max_entries = 10000);

	void setContext(const ChunkLoadContext &context) { m_context = context; }
	const ChunkLoadContext &getContext() const { return m_context; }

	ChunkLoadEntry &observe(v3s16 pos, u64 now_us,
			ChunkLoadState state = ChunkLoadState::Queued);
	void touch(v3s16 pos, u64 now_us);
	void setState(v3s16 pos, ChunkLoadState state, u64 now_us);
	void markLoading(v3s16 pos, u64 now_us);
	void markLoaded(v3s16 pos, u64 now_us);
	void markFailed(v3s16 pos, u64 now_us);
	void protectUntil(v3s16 pos, u64 until_us);

	bool contains(v3s16 pos) const;
	const ChunkLoadEntry *find(v3s16 pos) const;
	ChunkLoadEntry *find(v3s16 pos);

	std::size_t size() const { return m_entries.size(); }
	std::size_t loadingCount() const;
	u32 bufferCapacity() const { return m_buffer_capacity; }
	void setBufferCapacity(u32 capacity) { m_buffer_capacity = capacity; }
	u32 availableBufferSlots() const;
	std::size_t maxEntries() const { return m_max_entries; }
	void setMaxEntries(std::size_t max_entries) { m_max_entries = max_entries; }

	// Recomputes sort keys for every table row.
	void recomputeSortKeys();

	// Sorts the existing pointer order by sort key.
	void sortOrder();

	// Recomputes sort keys and rebuilds the per-frame sorted order.
	void updateAndSort();

	const std::vector<ChunkLoadEntry *> &orderedEntries() const
	{
		return m_order;
	}
	std::vector<v3s16> orderedPositions() const;

	// Claims up to max_count queued chunks while respecting the load buffer.
	std::vector<v3s16> claimPending(u32 max_count, u64 now_us = 0);

	bool isProtected(v3s16 pos, u64 now_us) const;
	std::vector<v3s16> protectedPositions(u64 now_us) const;

	void prune(u64 now_us, std::size_t max_entries, u64 retention_us);
	void clear();

	static float calculateSortKey(const ChunkLoadEntry &entry,
			const ChunkLoadContext &context,
			float *predicted_distance = nullptr,
			float *predicted_eta_seconds = nullptr);
	static std::vector<v3f> trajectorySamples(const ChunkLoadContext &context,
			int sample_count = TRAJECTORY_SAMPLE_COUNT);

private:
	std::unordered_map<v3s16, ChunkLoadEntry> m_entries;
	std::vector<ChunkLoadEntry *> m_order;
	ChunkLoadContext m_context;
	std::size_t m_max_entries;
	u32 m_buffer_capacity = 50;
};
