-- The request file an action leaves for the watcher: Rex has no way for an
-- action (which runs in the server) to message a running script.
local dir = debug.getinfo(1, "S").source:match("^@?(.*/)") or "./"
local sys = dofile(dir .. "sys.lua")
local json = dofile(dir .. "json.lua")
local state = dofile(dir .. "state.lua")

local M = {}

function M.request(session_id, block_id)
	state.ensure()
	local ok = sys.write_atomic(state.path("toggle-request.json"), json.encode({ session_id = session_id, block_id = block_id }))
	return ok
end

--- Returns the pending request (and removes it), or nil.
function M.take()
	local req = state.read("toggle-request.json")
	if req then
		state.remove("toggle-request.json")
	end
	return type(req) == "table" and req or nil
end

--- Asks the watcher to throw the index away and scan everything again.
function M.request_rescan()
	state.ensure()
	return sys.write_atomic(state.path("rescan-request.json"), "{}")
end

function M.take_rescan()
	local text = sys.read_file(state.path("rescan-request.json"))
	if text then
		state.remove("rescan-request.json")
		return true
	end
	return false
end

return M
