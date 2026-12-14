-- Small JSON files of the dashboard (its caches), under
-- ~/.config/rex/state/rex-session-tree/. Written atomically. A store is a
-- directory; the module functions work on the default store (RST_STATE_DIR or
-- the real state dir), M.open(dir) gives one for another directory (tests).
local dir = debug.getinfo(1, "S").source:match("^@?(.*/)") or "./"
local sys = dofile(dir .. "sys.lua")
local json = dofile(dir .. "json.lua")

local Store = {}
Store.__index = Store

--- dir: a path or a function returning one.
function Store.new(d)
	return setmetatable({ dirf = type(d) == "function" and d or function() return d end, last = {} }, Store)
end

function Store:dir()
	return self.dirf()
end

function Store:path(name)
	return self:dir() .. "/" .. name
end

--- Creates the folder (or a sub folder of it).
function Store:ensure(sub)
	sys.mkdir_p(sub and (self:dir() .. "/" .. sub) or self:dir())
end

--- Returns the decoded value and the raw text (nil when missing or invalid).
function Store:read(name)
	local text = sys.read_file(self:path(name))
	if not text then
		return nil
	end
	return json.decode(text), text
end

--- Returns true when the file was (re)written. opts.fast: rex.json.encode
--- (unordered keys, so no skip for unchanged text); else the sorted encoder
--- and a skip when the text equals the last one written.
function Store:write(name, value, opts)
	local fast = opts and opts.fast
	local text = fast and json.encode_fast(value) or json.encode(value)
	if not fast and self.last[name] == text then
		return false
	end
	if sys.write_atomic(self:path(name), text) then
		self.last[name] = (not fast) and text or nil
		return true, #text
	end
	return false
end

function Store:remove(name)
	self.last[name] = nil
	return os.remove(self:path(name))
end

local M = { Store = Store }

--- The `state=<dir>` argument: nil when absent, else the folder. An empty one
--- is an error (it used to fall back to the real state dir). Returns dir, err.
function M.check_arg(arg)
	if arg == nil then
		return nil
	end
	local d = tostring(arg)
	if d == "" or d == "true" then
		return nil, "state= needs a folder (an empty value would use the real state dir)"
	end
	return d
end

--- The `claude_dir=<dir>` argument: nil when absent, else the folder (the
--- Claude data dir, with projects/ and sessions/). An empty value is an error.
--- Returns dir, err.
function M.check_claude_arg(arg)
	if arg == nil then
		return nil
	end
	local d = tostring(arg)
	if d == "" or d == "true" then
		return nil, "claude_dir= needs a folder (an empty value would use the real ~/.claude)"
	end
	return d
end

function M.open(d)
	return Store.new(d)
end

local default = Store.new(function()
	local d = os.getenv("RST_STATE_DIR")
	if d and d ~= "" then
		return d
	end
	return sys.home .. "/.config/rex/state/rex-session-tree"
end)
M.default = default

function M.dir() return default:dir() end
function M.path(name) return default:path(name) end
function M.ensure(sub) return default:ensure(sub) end
function M.read(name) return default:read(name) end
function M.write(name, value, opts) return default:write(name, value, opts) end

return M
