#!/usr/bin/env bash

set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
CXX="${CXX:-g++}"
CC="${CC:-gcc}"
WORK_DIR="${TMPDIR:-/tmp}/weighted-sampler-check-${$}"
mkdir -p "$WORK_DIR"

echo "== C++ behavioral, concurrency, and robustness checks =="
"$CXX" -std=c++17 -O2 -g -Wall -Wextra -Wpedantic -Werror \
	-I"$ROOT/src" -pthread \
	"$ROOT/tools/weighted_sampler/weighted_sampler_check.cpp" \
	-o "$WORK_DIR/weighted_sampler_check"
"$WORK_DIR/weighted_sampler_check"

echo "== overhead benchmark against classic cumulative scan =="
"$CXX" -std=c++17 -O3 -Wall -Wextra -Werror \
	-I"$ROOT/src" -pthread \
	"$ROOT/tools/weighted_sampler/weighted_sampler_bench.cpp" \
	-o "$WORK_DIR/weighted_sampler_bench"
if command -v taskset >/dev/null 2>&1; then
	taskset -c 0 "$WORK_DIR/weighted_sampler_bench"
else
	"$WORK_DIR/weighted_sampler_bench"
fi

echo "== Lua 5.1 module specification =="
LUA_SOURCES="lua.c lapi.c lauxlib.c lbaselib.c lcode.c ldblib.c ldebug.c ldo.c \
ldump.c lfunc.c lgc.c linit.c liolib.c llex.c lmathlib.c lmem.c loadlib.c \
lobject.c lopcodes.c loslib.c lparser.c lstate.c lstring.c lstrlib.c ltable.c \
ltablib.c ltm.c lundump.c lvm.c lzio.c"
LUA_OBJECTS=()
for source in $LUA_SOURCES; do
	object="$WORK_DIR/${source%.c}.o"
	"$CC" -std=c99 -O2 -I"$ROOT/lib/lua/src" -c \
		"$ROOT/lib/lua/src/$source" -o "$object"
	LUA_OBJECTS+=("$object")
done
"$CXX" -o "$WORK_DIR/lua51" "${LUA_OBJECTS[@]}" -lm -ldl
(cd "$ROOT" && "$WORK_DIR/lua51" \
	"tools/weighted_sampler/run_lua_spec.lua")

echo "== Catch2 integration test =="
"$CXX" -std=c++17 -O2 -g -Wall -Wextra \
	-I"$ROOT/src" -I"$ROOT/lib/catch2" -pthread -DCATCH_CONFIG_NOSTDOUT \
	-c "$ROOT/lib/catch2/catch_amalgamated.cpp" \
	-o "$WORK_DIR/catch_amalgamated.o"
"$CXX" -std=c++17 -O2 -g -Wall -Wextra \
	-I"$ROOT/src" -I"$ROOT/lib/catch2" -pthread \
	-c "$ROOT/src/unittest/test_weighted_sampler.cpp" \
	-o "$WORK_DIR/test_weighted_sampler.o"
cat > "$WORK_DIR/catch_streams.cpp" <<'EOF'
#include <iostream>
namespace Catch {
std::ostream &cout() { return std::cout; }
std::ostream &clog() { return std::clog; }
std::ostream &cerr() { return std::cerr; }
} // namespace Catch
EOF
"$CXX" -std=c++17 -O2 -g -Wall -Wextra \
	-I"$ROOT/src" -I"$ROOT/lib/catch2" -pthread \
	-c "$WORK_DIR/catch_streams.cpp" -o "$WORK_DIR/catch_streams.o"
"$CXX" -std=c++17 -O2 -g -pthread \
	"$WORK_DIR/test_weighted_sampler.o" \
	"$WORK_DIR/catch_amalgamated.o" \
	"$WORK_DIR/catch_streams.o" \
	-o "$WORK_DIR/weighted_catch_test"
"$WORK_DIR/weighted_catch_test" --reporter compact

echo "All weighted sampler checks passed."
