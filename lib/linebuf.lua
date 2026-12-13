-- PURE. Turns chunks of output (which may end mid-line) into complete lines.
local M = {}
M.__index = M

function M.new()
	return setmetatable({ rest = "" }, M)
end

--- Adds a chunk; returns the complete lines it finished (no newline, a
--- trailing \r dropped), in order. Empty lines are kept out.
function M:feed(chunk)
	local out = {}
	if chunk == nil or chunk == "" then
		return out
	end
	local data = self.rest .. chunk
	local pos = 1
	while true do
		local nl = data:find("\n", pos, true)
		if not nl then
			break
		end
		local line = data:sub(pos, nl - 1)
		if line:sub(-1) == "\r" then
			line = line:sub(1, -2)
		end
		if line ~= "" then
			out[#out + 1] = line
		end
		pos = nl + 1
	end
	self.rest = data:sub(pos)
	return out
end

--- The unfinished last line (the process ended without a newline), or nil.
function M:flush()
	local r = self.rest
	self.rest = ""
	if r:sub(-1) == "\r" then
		r = r:sub(1, -2)
	end
	if r ~= "" then
		return r
	end
	return nil
end

return M
