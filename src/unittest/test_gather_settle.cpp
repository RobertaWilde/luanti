// Luanti
// SPDX-License-Identifier: LGPL-2.1-or-later

#include "test.h"

#include "mock_server.h"
#include "server.h"

class TestGatherSettle : public TestBase
{
public:
	TestGatherSettle() { TestManager::registerTestModule(this); }
	const char *getName() { return "TestGatherSettle"; }

	void runTests(IGameDef *gamedef);

	void testSettlement(Server &server);
	void testPerformance(Server &server);
};

static TestGatherSettle g_test_instance;

void TestGatherSettle::runTests(IGameDef *gamedef)
{
	MockServer server(getTestTempDirectory());

	server.createScripting();
	try {
		auto builtin = ScriptApiBase::getBuiltinLuaPath() + DIR_DELIM;
		auto script = server.getScriptIface();
		script->loadBuiltin();
		script->loadScript(builtin + "game" DIR_DELIM "tests" DIR_DELIM
			"test_gather_settle.lua");
	} catch (ModError &e) {
		rawstream << e.what() << std::endl;
		num_tests_failed = 1;
		return;
	}

	TEST(testSettlement, server);
	TEST(testPerformance, server);
}

// Calls a core.__helper_* Lua function with no arguments and returns the
// first return value as a number (bools convert to 0/1).
static double call_helper(lua_State *L, const char *name)
{
	double ret = 0;
	int error_handler = PUSH_ERROR_HANDLER(L);

	lua_getglobal(L, "core");
	lua_getfield(L, -1, name);
	int result = lua_pcall(L, 0, 1, error_handler);
	if (result == 0) {
		if (lua_isboolean(L, -1))
			ret = lua_toboolean(L, -1) ? 1 : 0;
		else
			ret = lua_tonumber(L, -1);
	} else {
		errorstream << lua_tostring(L, -1) << std::endl; // Error msg
	}

	lua_settop(L, 0);
	return ret;
}

void TestGatherSettle::testSettlement(Server &server)
{
	lua_State *L = server.getScriptIface()->getStack();
	UASSERT(call_helper(L, "__helper_test_gather_settle") == 1);
}

void TestGatherSettle::testPerformance(Server &server)
{
	lua_State *L = server.getScriptIface()->getStack();
	double elapsed_us = call_helper(L, "__helper_bench_gather_settle");
	// 10000 fully-ledgered settlements with mock adapters must stay well
	// below a generous 2 s budget (the hot path is O(1) per settlement).
	// The production <= 1.05x gate is measured against the real engine
	// inventory/entity adapters by the gathering benchmark.
	UASSERT(elapsed_us > 0.0);
	UASSERT(elapsed_us < 2000000.0);
}
