-- cwd -> repo key. The key is the realpath of git's common dir, so worktrees of
-- one repo share it; a directory outside git is its own "cwd:<path>" repo.
-- Results are memoised per process.
local dir = debug.getinfo(1, "S").source:match("^@?(.*/)") or "./"
local sys = dofile(dir .. "sys.lua")
local json = dofile(dir .. "json.lua")

local M = {}
M.__index = M

--- opts.no_git: skip git; opts.map: cwd -> key (fixtures).
function M.new(opts)
	opts = opts or {}
	return setmetatable({ cache = {}, no_git = opts.no_git, map = opts.map or {} }, M)
end

function M:key(cwd)
	if not cwd or cwd == "" then
		return nil
	end
	local hit = self.cache[cwd]
	if hit then
		return hit
	end
	local key
	if self.no_git then
		key = self.map[cwd] or ("cwd:" .. cwd)
	else
		local r = sys.exec({
			"/bin/sh",
			"-c",
			'd=$(git -C "$1" rev-parse --path-format=absolute --git-common-dir 2>/dev/null) && cd "$d" && pwd -P',
			"sh",
			cwd,
		}, { timeout = 5 })
		local out = r and r.ok and r.stdout:match("^[^\n]+")
		key = out or ("cwd:" .. cwd)
	end
	self.cache[cwd] = key
	return key
end

--- A short name for a repo key.
function M.label(key)
	if not key then
		return "?"
	end
	local path = key:gsub("^cwd:", "")
	path = path:gsub("/+$", "")
	local base = path:match("[^/]+$") or path
	if base == ".git" then
		path = path:gsub("/%.git$", "")
		base = path:match("[^/]+$") or path
	end
	return (base:gsub("%.git$", ""))
end

--- Loads a fixture map file (JSON object cwd -> key).
function M.load_map(path)
	local text = sys.read_file(path)
	return text and json.decode(text) or {}
end

return M
