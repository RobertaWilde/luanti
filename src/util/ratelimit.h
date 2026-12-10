// Luanti
// SPDX-License-Identifier: LGPL-2.1-or-later

#pragma once

#include "porting.h"
#include "util/basic_macros.h"
#include <cstdint>

/*
	A simple per-client token bucket rate limiter.

	The bucket holds up to `burst` tokens and is refilled continuously at
	`rate_per_s` tokens per second. Every accepted request consumes one
	token; requests that would empty the bucket below zero are rejected so
	that a peer flooding packets cannot consume unbounded server time while
	well-behaved peers are unaffected by short bursts up to `burst`.
	Time is taken from porting::getTimeMs(). The allowAt() variant takes an
	explicit timestamp to make the logic unit testable.
*/
class RateLimiter
{
public:
	RateLimiter() = default;

	RateLimiter(float rate_per_s, float burst) :
		m_rate_per_s(rate_per_s),
		m_burst(burst),
		m_tokens(burst)
	{
		// m_last_time_ms stays zero; the clock is initialized lazily on the
		// first refill() so injected timestamps (allowAt) work in tests.
	}

	// Set rate and burst without starting the clock. Used when a limiter is
	// created before any packet can arrive.
	void init(float rate_per_s, float burst)
	{
		m_rate_per_s = rate_per_s;
		m_burst = burst;
		m_tokens = burst;
	}

	// Returns true if one token could be consumed, false if the bucket is
	// empty. Rejected requests are counted in dropped().
	bool allow()
	{
		if (m_rate_per_s <= 0.0f)
			return true;
		refill(porting::getTimeMs());
		if (m_tokens >= 1.0f) {
			m_tokens -= 1.0f;
			return true;
		}
		m_dropped++;
		return false;
	}

	// Testable variant of allow() with an explicit timestamp (milliseconds).
	bool allowAt(u64 time_ms)
	{
		if (m_rate_per_s <= 0.0f)
			return true;
		refill(time_ms);
		if (m_tokens >= 1.0f) {
			m_tokens -= 1.0f;
			return true;
		}
		m_dropped++;
		return false;
	}

	// Total number of rejected requests since construction.
	u32 dropped() const { return m_dropped; }

	float availableTokens() const { return m_tokens; }

private:
	void refill(u64 now_ms)
	{
		if (!m_clock_initialized) {
			m_clock_initialized = true;
			m_last_time_ms = now_ms;
			return;
		}
		if (now_ms <= m_last_time_ms)
			return;
		float elapsed_s = static_cast<float>(now_ms - m_last_time_ms) / 1000.0f;
		m_last_time_ms = now_ms;
		m_tokens = MYMIN(m_burst, m_tokens + elapsed_s * m_rate_per_s);
	}

	float m_rate_per_s = 0.0f;
	float m_burst = 0.0f;
	float m_tokens = 0.0f;
	u64 m_last_time_ms = 0;
	bool m_clock_initialized = false;
	u32 m_dropped = 0;
};
