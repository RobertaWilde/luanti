// Luanti
// SPDX-License-Identifier: LGPL-2.1-or-later

#include "test.h"

#include "util/ratelimit.h"

class TestRateLimit : public TestBase
{
public:
	TestRateLimit() { TestManager::registerTestModule(this); }
	const char *getName() { return "TestRateLimit"; }

	void runTests(IGameDef *gamedef);

	void testBurst();
	void testRefill();
	void testDroppedCounter();
	void testDisabled();
};

static TestRateLimit g_test_instance;

void TestRateLimit::runTests(IGameDef *gamedef)
{
	TEST(testBurst);
	TEST(testRefill);
	TEST(testDroppedCounter);
	TEST(testDisabled);
}

void TestRateLimit::testBurst()
{
	// 10 tokens/s, burst of 5: the first five requests pass immediately.
	RateLimiter limiter(10.0f, 5.0f);
	u64 t = 1000;
	for (int i = 0; i < 5; i++)
		UASSERT(limiter.allowAt(t));
	// The bucket is now empty and no time has passed.
	UASSERT(!limiter.allowAt(t));
	UASSERT(!limiter.allowAt(t));
}

void TestRateLimit::testRefill()
{
	// 100 tokens/s, burst of 10: drain the bucket first.
	RateLimiter limiter(100.0f, 10.0f);
	u64 t = 5000;
	for (int i = 0; i < 10; i++)
		UASSERT(limiter.allowAt(t));
	UASSERT(!limiter.allowAt(t));

	// After 10 ms exactly one token should be available again.
	t += 10;
	UASSERT(limiter.allowAt(t));
	UASSERT(!limiter.allowAt(t));

	// After a long pause the bucket is full again but never exceeds burst.
	t += 10000;
	for (int i = 0; i < 10; i++)
		UASSERT(limiter.allowAt(t));
	UASSERT(!limiter.allowAt(t));
}

void TestRateLimit::testDroppedCounter()
{
	RateLimiter limiter(1.0f, 2.0f);
	u64 t = 0;
	UASSERT(limiter.allowAt(t));
	UASSERT(limiter.allowAt(t));
	for (int i = 0; i < 7; i++)
		UASSERT(!limiter.allowAt(t));
	UASSERT(limiter.dropped() == 7);

	// Accepted requests do not increase the drop counter.
	t = 1000;
	UASSERT(limiter.allowAt(t));
	UASSERT(limiter.dropped() == 7);
}

void TestRateLimit::testDisabled()
{
	// A rate of zero disables limiting entirely.
	RateLimiter limiter(0.0f, 3.0f);
	u64 t = 42;
	for (int i = 0; i < 100; i++)
		UASSERT(limiter.allowAt(t));
	UASSERT(limiter.dropped() == 0);
}
