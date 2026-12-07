// Luanti
// SPDX-License-Identifier: LGPL-2.1-or-later

#include "test.h"

#include "mock_server.h"
#include "server.h"

class TestPickupArbiter : public TestBase
{
public:
	TestPickupArbiter() { TestManager::registerTestModule(this); }
	const char *getName() { return "TestPickupArbiter"; }

	void runTests(IGameDef *gamedef);

	void testArbitration(Server &server);
	void testPerformance(Server &server);
};

static TestPickupArbiter g_test_instance;

void TestPickupArbiter::runTests(IGameDef *gamedef)
{
	MockServer server(getTestTempDirectory());

	server.createScripting();
	try {
		auto builtin = ScriptApiBase::getBuiltinLuaPath() + DIR_DELIM;
		auto script = server.getScriptIface();
		script->loadBuiltin();
		script->loadScript(builtin + "game" DIR_DELIM "tests" DIR_DELIM
			"test_pickup_arbiter.lua");
	} catch (ModError &e) {
		rawstream << e.what() << std::endl;
		num_tests_failed = 1;
		return;
	}

	TEST(testArbitration, server);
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

void TestPickupArbiter::testArbitration(Server &server)
{
	lua_State *L = server.getScriptIface()->getStack();
	UASSERT(call_helper(L, "__helper_test_pickup_arbiter") == 1);
}

void TestPickupArbiter::testPerformance(Server &server)
{
	lua_State *L = server.getScriptIface()->getStack();
	double elapsed_us = call_helper(L, "__helper_bench_pickup_arbiter");
	// 1000 concurrent pickups must cost less than 5 ms in total.
	UASSERT(elapsed_us < 5000);
}
