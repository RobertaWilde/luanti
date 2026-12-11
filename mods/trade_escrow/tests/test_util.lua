local Test = {}

Test.passed = 0
Test.failed = 0
Test.failures = {}

local function values_equal(left, right)
	if type(left) ~= type(right) then
		return false
	end
	if type(left) ~= "table" then
		return left == right
	end
	local seen = {}
	for key, value in pairs(left) do
		seen[key] = true
		if not values_equal(value, right[key]) then
			return false
		end
	end
	for key in pairs(right) do
		if not seen[key] then
			return false
		end
	end
	return true
end

function Test.group(name)
	print("[" .. name .. "]")
end

function Test.ok(condition, name)
	if condition then
		Test.passed = Test.passed + 1
		print("  ok - " .. name)
	else
		Test.failed = Test.failed + 1
		table.insert(Test.failures, name)
		print("  FAIL - " .. name)
	end
end

function Test.equal(actual, expected, name)
	Test.ok(values_equal(actual, expected), name .. string.format(" (expected=%s, actual=%s)",
		tostring(expected), tostring(actual)))
end

Test.eq = Test.equal

function Test.summary()
	print(string.format("%d passed, %d failed", Test.passed, Test.failed))
	if Test.failed > 0 then
		for _, name in ipairs(Test.failures) do
			print("FAILED: " .. name)
		end
	end
	return Test.failed == 0
end

function Test.exit()
	os.exit(Test.summary() and 0 or 1)
end

return Test
