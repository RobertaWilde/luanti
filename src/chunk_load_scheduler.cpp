#include "chunk_load_scheduler.h"

#include <algorithm>
#include <chrono>
#include <cmath>

namespace
{

u64 currentTimeUs()
{
	using namespace std::chrono;
	return static_cast<u64>(
			duration_cast<microseconds>(steady_clock::now().time_since_epoch()).count());
}

float clamp01(float value)
{
	return std::clamp(value, 0.0f, 1.0f);
}

v3f normalizedDirection(const v3f &value, const v3f &fallback)
{
	const float length_sq = value.getLengthSQ();
	if (length_sq <= 1.0e-12f)
		return fallback;
	return value / std::sqrt(length_sq);
}

} // namespace

ChunkLoadScheduler::ChunkLoadScheduler(std::size_t max_entries) :
	m_max_entries(max_entries)
{
	m_order.reserve(m_max_entries);
}

ChunkLoadEntry &ChunkLoadScheduler::observe(v3s16 pos, u64 now_us,
		ChunkLoadState state)
{
	auto it = m_entries.find(pos);
	if (it == m_entries.end()) {
		it = m_entries.emplace(pos, ChunkLoadEntry{}).first;
		it->second.chunk_pos = pos;
		it->second.load_state = state;
		it->second.last_access_us = now_us;
	} else {
		it->second.last_access_us = now_us;
	}
	return it->second;
}

void ChunkLoadScheduler::touch(v3s16 pos, u64 now_us)
{
	observe(pos, now_us);
}

void ChunkLoadScheduler::setState(v3s16 pos, ChunkLoadState state, u64 now_us)
{
	ChunkLoadEntry &entry = observe(pos, now_us);
	entry.load_state = state;
}

void ChunkLoadScheduler::markLoading(v3s16 pos, u64 now_us)
{
	setState(pos, ChunkLoadState::Loading, now_us);
}

void ChunkLoadScheduler::markLoaded(v3s16 pos, u64 now_us)
{
	setState(pos, ChunkLoadState::Loaded, now_us);
}

void ChunkLoadScheduler::markFailed(v3s16 pos, u64 now_us)
{
	setState(pos, ChunkLoadState::Failed, now_us);
}

void ChunkLoadScheduler::protectUntil(v3s16 pos, u64 until_us)
{
	observe(pos, until_us).protected_until_us = until_us;
}

bool ChunkLoadScheduler::contains(v3s16 pos) const
{
	return m_entries.find(pos) != m_entries.end();
}

const ChunkLoadEntry *ChunkLoadScheduler::find(v3s16 pos) const
{
	auto it = m_entries.find(pos);
	return it == m_entries.end() ? nullptr : &it->second;
}

ChunkLoadEntry *ChunkLoadScheduler::find(v3s16 pos)
{
	auto it = m_entries.find(pos);
	return it == m_entries.end() ? nullptr : &it->second;
}

std::size_t ChunkLoadScheduler::loadingCount() const
{
	std::size_t count = 0;
	for (const auto &[pos, entry] : m_entries) {
		if (entry.load_state == ChunkLoadState::Loading)
			++count;
	}
	return count;
}

u32 ChunkLoadScheduler::availableBufferSlots() const
{
	const u32 loading = static_cast<u32>(std::min<std::size_t>(loadingCount(),
			std::numeric_limits<u32>::max()));
	return m_buffer_capacity > loading ? m_buffer_capacity - loading : 0;
}

std::vector<v3f> ChunkLoadScheduler::trajectorySamples(
		const ChunkLoadContext &context, int sample_count)
{
	sample_count = std::max(2, sample_count);
	std::vector<v3f> samples;
	samples.reserve(static_cast<std::size_t>(sample_count));

	for (int i = 0; i < sample_count; ++i) {
		const float t = context.prediction_horizon *
				static_cast<float>(i) / static_cast<float>(sample_count - 1);
		const v3f predicted = context.player_position +
				context.velocity * t +
				context.gravity * (0.5f * t * t);
		samples.push_back(predicted);
	}
	return samples;
}

float ChunkLoadScheduler::calculateSortKey(const ChunkLoadEntry &entry,
		const ChunkLoadContext &context,
		float *predicted_distance, float *predicted_eta_seconds)
{
	const v3f center(
			static_cast<float>(entry.chunk_pos.X) + 0.5f,
			static_cast<float>(entry.chunk_pos.Y) + 0.5f,
			static_cast<float>(entry.chunk_pos.Z) + 0.5f);

	const v3f from_player = center - context.player_position;
	const float player_distance = std::sqrt(from_player.getLengthSQ());

	const v3f from_camera = center - context.camera_position;
	const float camera_distance = std::sqrt(from_camera.getLengthSQ());

	const float speed = context.velocity.getLength();
	// Keep stationary players on distance/view ordering instead of inventing
	// a movement corridor. Fast horizontal motion and downward falls activate it.
	const float prediction_weight = context.grounded ? 0.0f : std::clamp(
			std::max(speed / 0.25f, -context.velocity.Y / 1.0f), 0.0f, 1.0f);

	// Distance from the chunk center to the sampled fall/velocity trajectory.
	float best_trajectory_distance_sq = std::numeric_limits<float>::infinity();
	float best_eta = 0.0f;
	for (int i = 0; i < TRAJECTORY_SAMPLE_COUNT; ++i) {
		const float t = context.prediction_horizon *
				static_cast<float>(i) /
				static_cast<float>(TRAJECTORY_SAMPLE_COUNT - 1);
		v3f trajectory_point = context.player_position +
				context.velocity * t +
				context.gravity * (0.5f * t * t);
		const float distance_sq = (center - trajectory_point).getLengthSQ();
		if (distance_sq < best_trajectory_distance_sq) {
			best_trajectory_distance_sq = distance_sq;
			best_eta = t;
		}
	}
	const float trajectory_distance = std::sqrt(best_trajectory_distance_sq);
	const float reported_trajectory_distance =
			prediction_weight > 0.0f ? trajectory_distance :
			std::numeric_limits<float>::infinity();
	const float reported_eta = prediction_weight > 0.0f ? best_eta :
			std::numeric_limits<float>::infinity();

	if (predicted_distance)
		*predicted_distance = reported_trajectory_distance;
	if (predicted_eta_seconds)
		*predicted_eta_seconds = reported_eta;

	// Distance is the stable baseline, as in the old distance-priority queue.
	const float distance_cost = 0.2f * player_distance;

	// Velocity-direction alignment. A stationary player has no direction bias.
	float velocity_cost = 0.0f;
	if (speed > 0.05f) {
		const v3f velocity_direction = context.velocity / speed;
		const v3f toward_chunk = normalizedDirection(from_player, velocity_direction);
		const float alignment = std::clamp(
				toward_chunk.dotProduct(velocity_direction), -1.0f, 1.0f);
		velocity_cost = 1.5f * (1.0f - alignment);
	}

	// Camera/look-direction alignment. Very close chunks are always relevant.
	float sight_cost = 0.0f;
	if (camera_distance > 1.25f) {
		const v3f toward_camera_chunk = normalizedDirection(from_camera, v3f(0, 0, 1));
		const v3f view_direction = normalizedDirection(context.view_direction, v3f(0, 0, 1));
		const float alignment = std::clamp(
				toward_camera_chunk.dotProduct(view_direction), -1.0f, 1.0f);
		sight_cost = 1.0f * (1.0f - alignment);
	}

	const float prediction_cost = prediction_weight * 2.5f * std::clamp(
			trajectory_distance / PREDICTION_MATCH_RADIUS_BLOCKS, 0.0f, 4.0f);
	const float eta_cost = prediction_weight * 0.35f * clamp01(
			best_eta / std::max(context.prediction_horizon, 1.0e-4f));

	float state_cost = 0.0f;
	switch (entry.load_state) {
	case ChunkLoadState::Queued:
		state_cost = 0.0f;
		break;
	case ChunkLoadState::Loading:
		state_cost = 0.25f;
		break;
	case ChunkLoadState::Failed:
		state_cost = 2.0f;
		break;
	case ChunkLoadState::Loaded:
		state_cost = 4.0f;
		break;
	}

	float sort_key = state_cost + distance_cost + velocity_cost +
			sight_cost + prediction_cost + eta_cost;
	if (!std::isfinite(sort_key))
		sort_key = std::numeric_limits<float>::max();
	return sort_key;
}

void ChunkLoadScheduler::recomputeSortKeys()
{
	m_order.clear();
	m_order.reserve(m_entries.size());

	const u64 now = m_context.now_us;
	for (auto &[pos, entry] : m_entries) {
		entry.sort_key = calculateSortKey(entry, m_context,
				&entry.predicted_distance, &entry.predicted_eta_seconds);

		if (now != 0) {
			if (entry.load_state == ChunkLoadState::Loading) {
				entry.protected_until_us = std::max(entry.protected_until_us,
						now + LOADING_PROTECTION_US);
			}
			if (entry.predicted_distance <= PREDICTION_MATCH_RADIUS_BLOCKS) {
				entry.protected_until_us = std::max(entry.protected_until_us,
						now + PREDICTION_PROTECTION_US);
			}
		}
		m_order.push_back(&entry);
	}
}

void ChunkLoadScheduler::sortOrder()
{
	std::sort(m_order.begin(), m_order.end(),
			[](const ChunkLoadEntry *left, const ChunkLoadEntry *right) {
				if (left->sort_key < right->sort_key)
					return true;
				if (right->sort_key < left->sort_key)
					return false;
				if (left->last_access_us != right->last_access_us)
					return left->last_access_us > right->last_access_us;
				return left->chunk_pos < right->chunk_pos;
			});
}

void ChunkLoadScheduler::updateAndSort()
{
	recomputeSortKeys();
	sortOrder();
}

std::vector<v3s16> ChunkLoadScheduler::orderedPositions() const
{
	std::vector<v3s16> positions;
	positions.reserve(m_order.size());
	for (const ChunkLoadEntry *entry : m_order)
		positions.push_back(entry->chunk_pos);
	return positions;
}

std::vector<v3s16> ChunkLoadScheduler::claimPending(u32 max_count, u64 now_us)
{
	if (m_order.empty())
		updateAndSort();

	if (now_us == 0)
		now_us = m_context.now_us != 0 ? m_context.now_us : currentTimeUs();

	const u32 slots = availableBufferSlots();
	const u32 wanted = std::min(max_count, slots);
	std::vector<v3s16> claimed;
	claimed.reserve(wanted);

	for (ChunkLoadEntry *entry : m_order) {
		if (claimed.size() >= wanted)
			break;
		if (entry->load_state != ChunkLoadState::Queued)
			continue;
		entry->load_state = ChunkLoadState::Loading;
		entry->last_access_us = now_us;
		claimed.push_back(entry->chunk_pos);
	}
	return claimed;
}

bool ChunkLoadScheduler::isProtected(v3s16 pos, u64 now_us) const
{
	const ChunkLoadEntry *entry = find(pos);
	if (!entry)
		return false;
	if (entry->load_state == ChunkLoadState::Loading)
		return true;

	if (now_us == 0)
		now_us = m_context.now_us;
	if (now_us == 0)
		return false;

	if (entry->protected_until_us > now_us)
		return true;
	if (entry->last_access_us != 0 &&
			now_us - entry->last_access_us <= RECENT_ACCESS_PROTECTION_US)
		return true;
	return false;
}

std::vector<v3s16> ChunkLoadScheduler::protectedPositions(u64 now_us) const
{
	std::vector<v3s16> positions;
	for (const auto &[pos, entry] : m_entries) {
		if (isProtected(pos, now_us))
			positions.push_back(pos);
	}
	return positions;
}

void ChunkLoadScheduler::prune(u64 now_us, std::size_t max_entries,
		u64 retention_us)
{
	if (retention_us != std::numeric_limits<u64>::max()) {
		for (auto it = m_entries.begin(); it != m_entries.end();) {
			const ChunkLoadEntry &entry = it->second;
			const bool expired = entry.last_access_us != 0 &&
					now_us - entry.last_access_us > retention_us;
			if (expired && entry.load_state != ChunkLoadState::Loading &&
					!isProtected(entry.chunk_pos, now_us)) {
				it = m_entries.erase(it);
			} else {
				++it;
			}
		}
	}

	if (m_entries.size() > max_entries) {
		std::vector<ChunkLoadEntry *> removable;
		removable.reserve(m_entries.size() - max_entries);
		for (auto &[pos, entry] : m_entries) {
			if (entry.load_state != ChunkLoadState::Loading &&
					!isProtected(pos, now_us)) {
				removable.push_back(&entry);
			}
		}
		std::sort(removable.begin(), removable.end(),
				[](const ChunkLoadEntry *left, const ChunkLoadEntry *right) {
					if (left->last_access_us != right->last_access_us)
						return left->last_access_us < right->last_access_us;
					return left->sort_key > right->sort_key;
				});

		const std::size_t excess = m_entries.size() - max_entries;
		const std::size_t remove_count = std::min(excess, removable.size());
		for (std::size_t i = 0; i < remove_count; ++i)
			m_entries.erase(removable[i]->chunk_pos);
	}

	m_order.clear();
}

void ChunkLoadScheduler::clear()
{
	m_entries.clear();
	m_order.clear();
}
