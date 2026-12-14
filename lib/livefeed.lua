-- Non-blocking read of the live Claude Code sessions (~/.claude/sessions/<pid>.json,
-- never the *.key files). One cycle = one `find ... stat` (which files exist and
-- changed), a read of only the changed files, and one `ps` for the pid-reuse
-- guard. All commands run through a lib/jobs.lua scheduler.
local dir = debug.getinfo(1, "S").source:match("^@?(.*/)") or "./"
local sys = dofile(dir .. "sys.lua")
local live = dofile(dir .. "live.lua")
local jobs_mod = dofile(dir .. "jobs.lua")

local M = {}
M.__index = M

--- o: jobs, claude_dir, read_file
function M.new(o)
	return setmetatable({
		jobs = o.jobs,
		sdir = (o.claude_dir or (sys.home .. "/.claude")) .. "/sessions",
		read_file = o.read_file or sys.read_file,
		files = {}, -- pid -> { sig, s }
		running = false,
		reads = 0, -- files read so far (for tests and the debug log)
	}, M)
end

--- Starts a cycle unless one is running. cb(map) gets sessionId -> live entry
--- (see live.build); it is not called when the cycle was cancelled.
function M:cycle(cb)
	if self.running then
		return false
	end
	self.running = true
	local seen = {}
	self.jobs:submit({
		kind = "ls",
		argv = { "find", self.sdir, "-maxdepth", "1", "-name", "[0-9]*.json", "-exec", "stat", "-f", "%z %Fm %N", "{}", "+" },
		timeout = 10,
		front = true,
		on_line = function(line)
			local size, mtime, path = line:match("^(%d+) ([%d.]+) (.+)$")
			local pid = path and live.pid_of_name(path:match("([^/]+)$"))
			if pid then
				seen[pid] = size .. " " .. mtime
			end
		end,
		on_done = function(res)
			if res.killed then
				self.running = false
				return
			end
			local found, pids = {}, {}
			for pid in pairs(self.files) do
				if not seen[pid] then
					self.files[pid] = nil
				end
			end
			local names = {}
			for pid in pairs(seen) do
				names[#names + 1] = pid
			end
			table.sort(names, function(a, b)
				return tonumber(a) < tonumber(b)
			end)
			for _, pid in ipairs(names) do
				local f = self.files[pid]
				if not f or f.sig ~= seen[pid] then
					self.reads = self.reads + 1
					local s = live.decode_file(pid, self.read_file(self.sdir .. "/" .. pid .. ".json"))
					f = { sig = seen[pid], s = s }
					self.files[pid] = f
				end
				if f.s then
					found[#found + 1] = f.s
					pids[#pids + 1] = pid
				end
			end
			if #found == 0 then
				self.running = false
				return cb({})
			end
			local argv = {}
			for i, a in ipairs(live.PS_ARGV) do
				argv[i] = a
			end
			argv[#argv + 1] = table.concat(pids, ",")
			local out = {}
			self.jobs:submit({
				kind = "ps",
				argv = argv,
				timeout = 10,
				front = true,
				on_line = function(line)
					out[#out + 1] = line
				end,
				on_done = function(r2)
					self.running = false
					if r2.killed then
						return
					end
					cb(live.build(found, live.parse_ps(table.concat(out, "\n"))))
				end,
			})
		end,
	})
	return true
end

--- Blocking one-shot read: a fresh feed, one cycle on a synchronous scheduler.
--- Returns sessionId -> { pid, status, kind, cwd, name, state } (state "busy"
--- or "idle"), empty when there is nothing live. opts.claude_dir, opts.read_file,
--- opts.spawn (default sys.spawn_sync).
function M.read_sync(opts)
	opts = opts or {}
	local jobs = jobs_mod.new({ spawn = opts.spawn or sys.spawn_sync })
	local feed = M.new({ jobs = jobs, claude_dir = opts.claude_dir, read_file = opts.read_file })
	local map = {}
	feed:cycle(function(m)
		map = m
	end)
	jobs:run_idle()
	return map
end

return M
