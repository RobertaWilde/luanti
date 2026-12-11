local Codec = {}

local function is_finite_number(value)
	return type(value) == "number" and value == value and value ~= math.huge and value ~= -math.huge
end

local function encode_string(value, output)
	output[#output + 1] = '"'
	local start = 1
	for index = 1, #value do
		local byte = string.byte(value, index)
		local escaped
		if byte == 34 then
			escaped = '\\"'
		elseif byte == 92 then
			escaped = '\\\\'
		elseif byte == 8 then
			escaped = '\\b'
		elseif byte == 12 then
			escaped = '\\f'
		elseif byte == 10 then
			escaped = '\\n'
		elseif byte == 13 then
			escaped = '\\r'
		elseif byte == 9 then
			escaped = '\\t'
		elseif byte < 32 then
			escaped = string.format('\\u%04x', byte)
		end
		if escaped then
			output[#output + 1] = string.sub(value, start, index - 1)
			output[#output + 1] = escaped
			start = index + 1
		end
	end
	output[#output + 1] = string.sub(value, start)
	output[#output + 1] = '"'
end

local encode_value

local function encode_key(key, output)
	if type(key) == "string" then
		encode_string(key, output)
	elseif type(key) == "number" then
		output[#output + 1] = tostring(key)
	else
		error("unsupported table key type: " .. type(key))
	end
end

local function array_length(value)
	local length = 0
	for key in pairs(value) do
		if type(key) ~= "number" or key % 1 ~= 0 or key < 1 then
			return nil
		end
		if key > length then
			length = key
		end
	end
	for index = 1, length do
		if value[index] == nil then
			return nil
		end
	end
	return length
end

local function encode_table(value, output)
	local length = array_length(value)
	if length then
		output[#output + 1] = "["
		for index = 1, length do
			if index > 1 then
				output[#output + 1] = ","
			end
			encode_value(value[index], output)
		end
		output[#output + 1] = "]"
		return
	end

	local keys = {}
	for key in pairs(value) do
		keys[#keys + 1] = key
	end
	table.sort(keys, function(left, right)
		local left_text = type(left) == "string" and left or tostring(left)
		local right_text = type(right) == "string" and right or tostring(right)
		return left_text < right_text
	end)

	output[#output + 1] = "{"
	for index, key in ipairs(keys) do
		if index > 1 then
			output[#output + 1] = ","
		end
		encode_key(key, output)
		output[#output + 1] = ":"
		encode_value(value[key], output)
	end
	output[#output + 1] = "}"
end

function encode_value(value, output)
	local value_type = type(value)
	if value == nil then
		output[#output + 1] = "null"
	elseif value_type == "boolean" then
		output[#output + 1] = tostring(value)
	elseif value_type == "number" then
		if not is_finite_number(value) then
			error("cannot encode non-finite number")
		end
		if value == math.floor(value) and math.abs(value) < 9007199254740992 then
			output[#output + 1] = string.format("%d", value)
		else
			output[#output + 1] = string.format("%.17g", value)
		end
	elseif value_type == "string" then
		encode_string(value, output)
	elseif value_type == "table" then
		encode_table(value, output)
	else
		error("unsupported value type: " .. value_type)
	end
end

function Codec.encode(value)
	local output = {}
	encode_value(value, output)
	return table.concat(output)
end

local Parser = {}
Parser.__index = Parser

function Parser.new(text)
	return setmetatable({ text = text, position = 1 }, Parser)
end

function Parser:peek()
	return string.sub(self.text, self.position, self.position)
end

function Parser:advance()
	local char = self:peek()
	self.position = self.position + 1
	return char
end

function Parser:skip_whitespace()
	while self.position <= #self.text do
		local char = self:peek()
		if char ~= " " and char ~= "\t" and char ~= "\n" and char ~= "\r" then
			break
		end
		self.position = self.position + 1
	end
end

function Parser:expect(char)
	self:skip_whitespace()
	if self:peek() ~= char then
		error(string.format("expected %q at byte %d", char, self.position))
	end
	self.position = self.position + 1
end

function Parser:parse_string()
	self:expect('"')
	local result = {}
	while self.position <= #self.text do
		local char = self:advance()
		if char == '"' then
			return table.concat(result)
		elseif char == "\\" then
			local escape = self:advance()
			local mapping = {
				['"'] = '"',
				["\\"] = "\\",
				["/"] = "/",
				b = "\b",
				f = "\f",
				n = "\n",
				r = "\r",
				t = "\t",
			}
			if mapping[escape] then
				result[#result + 1] = mapping[escape]
			elseif escape == "u" then
				local hex = string.sub(self.text, self.position, self.position + 3)
				self.position = self.position + 4
				local code = tonumber(hex, 16) or 0
				if code >= 0xD800 and code <= 0xDBFF then
					if string.sub(self.text, self.position, self.position + 1) == "\\u" then
						self.position = self.position + 2
						local low_hex = string.sub(self.text, self.position, self.position + 3)
						self.position = self.position + 4
						local low = tonumber(low_hex, 16) or 0
						code = 0x10000 + ((code - 0xD800) * 0x400) + (low - 0xDC00)
					end
				end
				if code < 0x80 then
					result[#result + 1] = string.char(code)
				elseif code < 0x800 then
					result[#result + 1] = string.char(0xC0 + math.floor(code / 0x40), 0x80 + code % 0x40)
				elseif code < 0x10000 then
					result[#result + 1] = string.char(0xE0 + math.floor(code / 0x1000),
						0x80 + math.floor(code / 0x40) % 0x40, 0x80 + code % 0x40)
				else
					result[#result + 1] = string.char(0xF0 + math.floor(code / 0x4000),
						0x80 + math.floor(code / 0x1000) % 0x40,
						0x80 + math.floor(code / 0x40) % 0x40, 0x80 + code % 0x40)
				end
			else
				error("invalid string escape at byte " .. self.position)
			end
		else
			result[#result + 1] = char
		end
	end
	error("unterminated string")
end

function Parser:parse_number()
	local start = self.position
	while self.position <= #self.text do
		local char = self:peek()
		if string.match(char, "[%d%+%-%.eE]") then
			self.position = self.position + 1
		else
			break
		end
	end
	local text = string.sub(self.text, start, self.position - 1)
	local value = tonumber(text)
	if value == nil then
		error("invalid number: " .. text)
	end
	return value
end

function Parser:parse_literal(literal, value)
	if string.sub(self.text, self.position, self.position + #literal - 1) ~= literal then
		error("expected " .. literal .. " at byte " .. self.position)
	end
	self.position = self.position + #literal
	return value
end

function Parser:parse_array()
	self:expect("[")
	local result = {}
	self:skip_whitespace()
	if self:peek() == "]" then
		self.position = self.position + 1
		return result
	end
	while true do
		result[#result + 1] = self:parse_value()
		self:skip_whitespace()
		local char = self:advance()
		if char == "]" then
			return result
		elseif char ~= "," then
			error("expected ',' or ']' at byte " .. self.position)
		end
		self:skip_whitespace()
	end
end

function Parser:parse_object()
	self:expect("{")
	local result = {}
	self:skip_whitespace()
	if self:peek() == "}" then
		self.position = self.position + 1
		return result
	end
	while true do
		self:skip_whitespace()
		local key = self:parse_string()
		self:skip_whitespace()
		self:expect(":")
		result[key] = self:parse_value()
		self:skip_whitespace()
		local char = self:advance()
		if char == "}" then
			return result
		elseif char ~= "," then
			error("expected ',' or '}' at byte " .. self.position)
		end
	end
end

function Parser:parse_value()
	self:skip_whitespace()
	local char = self:peek()
	if char == '"' then
		return self:parse_string()
	elseif char == "{" then
		return self:parse_object()
	elseif char == "[" then
		return self:parse_array()
	elseif char == "t" then
		return self:parse_literal("true", true)
	elseif char == "f" then
		return self:parse_literal("false", false)
	elseif char == "n" then
		return self:parse_literal("null", nil)
	elseif char and (string.match(char, "[%-%d]")) then
		return self:parse_number()
	end
	error("unexpected character " .. tostring(char) .. " at byte " .. self.position)
end

function Codec.decode(text)
	if type(text) ~= "string" then
		return nil, "codec input must be a string"
	end
	local parser = Parser.new(text)
	local ok, value = pcall(function()
		local result = parser:parse_value()
		parser:skip_whitespace()
		if parser.position <= #text then
			error("trailing data at byte " .. parser.position)
		end
		return result
	end)
	if not ok then
		return nil, value
	end
	return value
end

return Codec
