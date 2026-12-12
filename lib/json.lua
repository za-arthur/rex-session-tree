-- JSON for the extension. Decoding uses rex.json inside Rex and the vendored
-- rxi/json.lua (MIT, lib/json_rxi.lua) elsewhere. Encoding is our own so key
-- order is stable (sorted), which keeps golden files and change detection
-- deterministic.
local dir = debug.getinfo(1, "S").source:match("^@?(.*/)") or "./"
local M = {}

local rxi
local function vendored()
	rxi = rxi or dofile(dir .. "json_rxi.lua")
	return rxi
end

--- Returns the value, or nil and a message.
function M.decode(text)
	if type(text) ~= "string" or text == "" then
		return nil, "empty"
	end
	local ok, v, err
	if rawget(_G, "rex") and type(rex.json) == "table" and rawget(_G, "REX_ST_HEADLESS") == nil then
		ok, v, err = pcall(rex.json.decode, text)
	else
		ok, v = pcall(vendored().decode, text)
	end
	if not ok then
		return nil, tostring(v)
	end
	if v == nil then
		return nil, err or "null"
	end
	return v
end

local escapes = { ['"'] = '\\"', ["\\"] = "\\\\", ["\b"] = "\\b", ["\f"] = "\\f", ["\n"] = "\\n", ["\r"] = "\\r", ["\t"] = "\\t" }
local function str(s)
	return '"' .. s:gsub('[%c"\\]', function(c)
		return escapes[c] or string.format("\\u%04x", c:byte())
	end) .. '"'
end

local function is_array(t)
	local n = 0
	for k in pairs(t) do
		if type(k) ~= "number" then
			return false
		end
		n = n + 1
	end
	for i = 1, n do
		if t[i] == nil then
			return false
		end
	end
	return true
end

local function enc(v, out)
	local t = type(v)
	if t == "nil" then
		out[#out + 1] = "null"
	elseif t == "boolean" then
		out[#out + 1] = tostring(v)
	elseif t == "number" then
		if v ~= v or v == math.huge or v == -math.huge then
			out[#out + 1] = "null"
		elseif v == math.floor(v) and math.abs(v) < 2 ^ 53 then
			out[#out + 1] = string.format("%d", v)
		else
			out[#out + 1] = string.format("%.14g", v)
		end
	elseif t == "string" then
		out[#out + 1] = str(v)
	elseif t == "table" then
		if is_array(v) then
			out[#out + 1] = "["
			for i = 1, #v do
				if i > 1 then
					out[#out + 1] = ","
				end
				enc(v[i], out)
			end
			out[#out + 1] = "]"
		else
			local keys = {}
			for k in pairs(v) do
				keys[#keys + 1] = k
			end
			table.sort(keys, function(a, b)
				return tostring(a) < tostring(b)
			end)
			out[#out + 1] = "{"
			for i, k in ipairs(keys) do
				if i > 1 then
					out[#out + 1] = ","
				end
				out[#out + 1] = str(tostring(k)) .. ":"
				enc(v[k], out)
			end
			out[#out + 1] = "}"
		end
	else
		out[#out + 1] = "null"
	end
end

function M.encode(v)
	local out = {}
	enc(v, out)
	return table.concat(out)
end

return M
