-- Persistence layer for the cross-pool pity table.
--
-- Required table shape (one row per player x item category):
--
--   player_name | item_category | cumulative_count | last_output
--
-- On a real Luanti server every player owns a PlayerMetaRef, which is kept
-- in RAM while the player is online and written to the SQLite/PostgreSQL
-- backend when dirty. Each row is therefore an O(1) key/value lookup, never
-- a full-table scan. A small index key enumerates the existing categories so
-- resets and table snapshots stay O(rows).

local gacha_pity = rawget(_G, "gacha_pity") or {}
rawset(_G, "gacha_pity", gacha_pity)

local storage = {}
gacha_pity.storage = storage

-- Largest integer every supported Lua 5.1 / LuaJIT double can represent
-- exactly. Counts saturate here instead of overflowing into 2^53.
storage.MAX_COUNT = 9007199254740991 -- 2^53 - 1

local PREFIX = "gacha_pity:v1:"
local INDEX_KEY = PREFIX .. "__index__"

-- Category names can contain anything; the escape never produces ":" so the
-- row key space stays collision-free even for empty / binary names.
local function escape_category(category)
	return (tostring(category):gsub("[%z\1-\31\127:%%]", function(char)
		return string.format("%%%02X", string.byte(char))
	end))
end
storage.escape_category = escape_category

-- Packed row encoding. String packing avoids hash-table allocation on every
-- read; only the hot row of the current draw is ever decoded.
--   count \0 item_name \0 rarity \0 dedup_key
local function encode_row(row)
	local count = row.count
	if type(count) ~= "number" or count ~= count or count < 0 then
		count = 0
	end
	if count > storage.MAX_COUNT then
		count = storage.MAX_COUNT
	end
	count = math.floor(count)
	return table.concat({
		tostring(count),
		tostring(row.item_name or ""),
		tostring(row.rarity or ""),
		tostring(row.dedup_key or ""),
	}, "\0")
end
storage.encode_row = encode_row

-- Plain byte splitting: Lua 5.1 patterns cannot reliably match NUL bytes.
local function decode_row(blob)
	if type(blob) ~= "string" or blob == "" then
		return nil
	end
	local fields = {}
	local start_pos = 1
	for _ = 1, 3 do
		local sep = string.find(blob, "\0", start_pos, true)
		if not sep then
			return nil
		end
		fields[#fields + 1] = string.sub(blob, start_pos, sep - 1)
		start_pos = sep + 1
	end
	fields[4] = string.sub(blob, start_pos)
	local count = tonumber(fields[1]) or 0
	if count > storage.MAX_COUNT then
		count = storage.MAX_COUNT
	end
	return {
		count = count,
		item_name = fields[2],
		rarity = fields[3],
		dedup_key = fields[4],
	}
end
storage.decode_row = decode_row

-- Backend wrapper. `meta` is a PlayerMetaRef (get_string/set_string) or any
-- table implementing the same two methods (used by the benchmark harness).
function storage.new(meta)
	local store = {}
	store.meta = meta

	function store:row_key(category)
		return PREFIX .. escape_category(category)
	end

	function store:load_row(category)
		return decode_row(meta:get_string(store:row_key(category)))
	end

	function store:save_row(category, row)
		meta:set_string(store:row_key(category), encode_row(row))
		local index = store:load_index()
		index[tostring(category)] = true
		store:save_index(index)
	end

	function store:clear_row(category)
		meta:set_string(store:row_key(category), "")
		local index = store:load_index()
		index[tostring(category)] = nil
		store:save_index(index)
	end

	function store:load_index()
		local blob = meta:get_string(INDEX_KEY)
		local index = {}
		if type(blob) ~= "string" or blob == "" then
			return index
		end
		local pos = 1
		while pos <= #blob do
			local sep = string.find(blob, "\0", pos, true)
			if not sep then
				break
			end
			index[string.sub(blob, pos, sep - 1)] = true
			pos = sep + 1
		end
		return index
	end

	function store:save_index(index)
		local parts = {}
		for escaped in pairs(index) do
			parts[#parts + 1] = escaped .. "\0"
		end
		meta:set_string(INDEX_KEY, table.concat(parts))
	end

	-- Whole-table snapshot: the documented four columns, rebuilt from the
	-- index plus the per-category rows.
	function store:load_table()
		local rows = {}
		for category in pairs(store:load_index()) do
			local row = decode_row(meta:get_string(PREFIX .. escape_category(category)))
			if row then
				rows[category] = row
			end
		end
	return rows
	end

	function store:clear_table()
		for category in pairs(store:load_index()) do
			meta:set_string(PREFIX .. escape_category(category), "")
		end
		meta:set_string(INDEX_KEY, "")
	end

	return store
end

return storage
