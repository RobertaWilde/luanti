local failures = 0
local tests = 0

local function fail(message)
	failures = failures + 1
	print("FAIL: " .. tostring(message))
end

local assertion_table = {
	equal = function(expected, actual)
		if expected ~= actual then
			error(string.format("expected %s, got %s",
					tostring(expected), tostring(actual)), 2)
		end
	end,
	is_nil = function(value)
		if value ~= nil then
			error("expected nil, got " .. tostring(value), 2)
		end
	end,
	is_true = function(value)
		if not value then
			error("expected true", 2)
		end
	end,
	is_false = function(value)
		if value then
			error("expected false", 2)
		end
	end,
}

setmetatable(assertion_table, {
	__call = function(_, value, message)
		if not value then
			error(message or "assertion failed", 2)
		end
		return value
	end,
})

_G.assert = assertion_table

_G.describe = function(name, body)
	print("== " .. name .. " ==")
	local ok, error_message = pcall(body)
	if not ok then
		fail("describe " .. name .. ": " .. tostring(error_message))
	end
end

_G.it = function(name, body)
	tests = tests + 1
	local ok, error_message = pcall(body)
	if ok then
		print("PASS " .. name)
	else
		fail(name .. ": " .. tostring(error_message))
	end
end

dofile("builtin/common/tests/weighted_sampler_spec.lua")

print(string.format("\nLua spec: %d tests, %d failures", tests, failures))
os.exit(failures == 0 and 0 or 1)
