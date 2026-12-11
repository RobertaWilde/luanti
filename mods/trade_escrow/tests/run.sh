#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
MOD_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
BENCH_COUNT="${1:-1000}"
REPO_ROOT="$(cd "${SCRIPT_DIR}/../../.." && pwd)"

find_lua() {
	if [[ -n "${LUA:-}" ]]; then
		printf '%s\n' "${LUA}"
		return 0
	fi
	if [[ -n "${LUA_BIN:-}" ]]; then
		printf '%s\n' "${LUA_BIN}"
		return 0
	fi
	for candidate in lua5.4 lua5.3 lua5.2 lua5.1 luajit lua /tmp/te-lua/lua; do
		if command -v "${candidate}" >/dev/null 2>&1; then
			command -v "${candidate}"
			return 0
		elif [[ -x "${candidate}" ]]; then
			printf '%s\n' "${candidate}"
			return 0
		fi
	done
	local bootstrap="/tmp/trade_escrow_lua_runner"
	if [[ -x "${bootstrap}" ]]; then
		printf '%s\n' "${bootstrap}"
		return 0
	fi
	local lua_src="${REPO_ROOT}/lib/lua/src"
	if [[ ! -f "${lua_src}/lua.c" ]] || ! command -v cc >/dev/null 2>&1; then
		return 1
	fi
	echo "Building a Lua 5.1 runner from ${lua_src}..." >&2
	cc -O2 -w -DLUA_USE_POSIX -DLUA_USE_DLOPEN -I"${lua_src}" \
		"${lua_src}/lua.c" \
		$(find "${lua_src}" -maxdepth 1 -name 'l*.c' ! -name 'lua.c' ! -name 'luac.c' -printf '%p ') \
		-lm -ldl -o "${bootstrap}"
	printf '%s\n' "${bootstrap}"
}

if ! LUA="$(find_lua)"; then
	echo "No Lua interpreter was found and the bundled Lua source build failed." >&2
	exit 1
fi
echo "Lua runtime: ${LUA} ($("${LUA}" -v 2>&1 | head -1))"

echo "== syntax =="
"${LUA}" -e '
local files = {
	"'${MOD_DIR}'/init.lua",
	"'${MOD_DIR}'/core/codec.lua",
	"'${MOD_DIR}'/core/engine.lua",
	"'${MOD_DIR}'/tests/test_util.lua",
	"'${MOD_DIR}'/tests/fake_world.lua",
	"'${MOD_DIR}'/tests/harness.lua",
	"'${MOD_DIR}'/tests/engine_smoke.lua",
	"'${MOD_DIR}'/tests/adapter_smoke.lua",
	"'${MOD_DIR}'/tests/benchmark.lua",
}
for _, file in ipairs(files) do
	local ok, error_message = loadfile(file)
	if not ok then error(file .. ": " .. tostring(error_message)) end
end
print("syntax-ok")
'

echo "== transaction harness =="
"${LUA}" "${SCRIPT_DIR}/harness.lua"

echo "== Luanti wiring smoke =="
"${LUA}" "${SCRIPT_DIR}/engine_smoke.lua"

echo "== Luanti adapter smoke =="
"${LUA}" "${SCRIPT_DIR}/adapter_smoke.lua"

echo "== benchmark ${BENCH_COUNT} =="
"${LUA}" "${SCRIPT_DIR}/benchmark.lua" "${BENCH_COUNT}"

echo "trade_escrow tests passed"
