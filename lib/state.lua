-- Small JSON files shared between the watcher and the panels, under
-- ~/.config/rex/state/rex-session-tree/. Written atomically and only when the
-- content changed, so readers can poll cheaply.
local dir = debug.getinfo(1, "S").source:match("^@?(.*/)") or "./"
local sys = dofile(dir .. "sys.lua")
local json = dofile(dir .. "json.lua")

local M = {}
local last = {}

function M.dir()
	local d = os.getenv("RST_STATE_DIR")
	if d and d ~= "" then
		return d
	end
	return sys.home .. "/.config/rex/state/rex-session-tree"
end

function M.path(name)
	return M.dir() .. "/" .. name
end

function M.ensure()
	sys.mkdir_p(M.dir())
end

--- Returns the decoded value and the raw text (nil when missing or invalid).
function M.read(name)
	local text = sys.read_file(M.path(name))
	if not text then
		return nil
	end
	return json.decode(text), text
end

--- Returns true when the file was (re)written.
function M.write(name, value)
	local text = json.encode(value)
	if last[name] == text then
		return false
	end
	if sys.write_atomic(M.path(name), text) then
		last[name] = text
		return true
	end
	return false
end

function M.remove(name)
	os.remove(M.path(name))
	last[name] = nil
end

return M
