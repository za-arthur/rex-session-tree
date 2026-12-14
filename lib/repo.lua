-- cwd -> repo key. The key is the realpath of git's common dir, so worktrees of
-- one repo share it; a directory outside git is its own "cwd:<path>" repo.
-- Results are memoised per process.
local dir = debug.getinfo(1, "S").source:match("^@?(.*/)") or "./"
local sys = dofile(dir .. "sys.lua")
local json = dofile(dir .. "json.lua")
local jobs_mod = dofile(dir .. "jobs.lua")

local M = {}
M.__index = M

--- opts.no_git: skip git; opts.map: cwd -> key (fixtures).
function M.new(opts)
	opts = opts or {}
	return setmetatable({ cache = {}, no_git = opts.no_git, map = opts.map or {} }, M)
end

local KEY_SCRIPT = 'd=$(git -C "$1" rev-parse --path-format=absolute --git-common-dir 2>/dev/null) && cd "$d" && pwd -P'

--- Blocking key(): resolve_async on a synchronous scheduler. With no_git it
--- never asks git (map, else "cwd:<path>").
function M:key(cwd)
	if not cwd or cwd == "" then
		return nil
	end
	local hit = self.cache[cwd]
	if hit then
		return hit
	end
	if self.no_git then
		hit = self.map[cwd] or ("cwd:" .. cwd)
		self.cache[cwd] = hit
		return hit
	end
	local jobs = jobs_mod.new({ spawn = sys.spawn_sync })
	self:resolve_async(jobs, cwd, nil, function() end)
	jobs:run_idle()
	return self.cache[cwd]
end

--- Non-blocking key: asks git through a lib/jobs.lua scheduler. cb(key) runs
--- when the answer is memoised (at once when it already is). A second ask for a
--- cwd already being resolved only adds its callback. opts.front: ahead of the queue.
function M:resolve_async(jobs, cwd, opts, cb)
	if not cwd or cwd == "" then
		return
	end
	local hit = self.cache[cwd]
	if hit then
		if cb then
			cb(hit)
		end
		return
	end
	self.waiting = self.waiting or {}
	local w = self.waiting[cwd]
	if w then
		if cb then
			w[#w + 1] = cb
		end
		return
	end
	w = { cb }
	self.waiting[cwd] = w
	local out
	jobs:submit({
		kind = "git",
		argv = { "/bin/sh", "-c", KEY_SCRIPT, "sh", cwd },
		timeout = 5,
		front = opts and opts.front,
		on_line = function(line)
			out = out or line
		end,
		on_done = function(res)
			if res.killed then
				self.waiting[cwd] = nil
				return
			end
			local key = (res.ok and out) or ("cwd:" .. cwd)
			self.cache[cwd] = key
			self.waiting[cwd] = nil
			for _, f in ipairs(w) do
				f(key)
			end
		end,
	})
end

--- Number of cwds being resolved through resolve_async.
function M:resolving()
	local n = 0
	for _ in pairs(self.waiting or {}) do
		n = n + 1
	end
	return n
end

--- Non-blocking current branch of cwd (the short commit when detached);
--- cb(name|nil).
function M.branch_async(jobs, cwd, cb)
	local name
	jobs:submit({
		kind = "git",
		argv = { "/bin/sh", "-c", 'git -C "$1" branch --show-current 2>/dev/null', "sh", cwd },
		timeout = 5,
		front = true,
		on_line = function(line)
			name = name or line
		end,
		on_done = function(res)
			if res.killed then
				return
			end
			if name and name ~= "" then
				return cb(name)
			end
			local sha
			jobs:submit({
				kind = "git",
				argv = { "/bin/sh", "-c", 'git -C "$1" rev-parse --short HEAD 2>/dev/null', "sh", cwd },
				timeout = 5,
				front = true,
				on_line = function(line)
					sha = sha or line
				end,
				on_done = function(r2)
					if not r2.killed then
						cb(sha)
					end
				end,
			})
		end,
	})
end

--- Pre-fills the memo from a cwd -> key map (a saved one), without asking git.
--- Returns the number of entries taken.
function M:seed(map)
	local n = 0
	for cwd, key in pairs(type(map) == "table" and map or {}) do
		if type(cwd) == "string" and type(key) == "string" and not self.cache[cwd] then
			self.cache[cwd] = key
			n = n + 1
		end
	end
	return n
end

--- The memoised key for cwd, or nil when not resolved yet (never asks git).
function M:peek(cwd)
	return self.cache[cwd]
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
