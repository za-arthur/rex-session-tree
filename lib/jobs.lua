-- PURE job scheduler for external commands, with the process starting injected
-- (so it is testable). A job streams its stdout as complete lines; the lines
-- are queued as they arrive and handed to on_line in bounded batches by
-- drain(), so a burst of output never stalls the caller. At most limits[kind]
-- (default `default_limit`) jobs of a kind run at once; the rest wait.
--
--   jobs = Jobs.new{ spawn = fn(argv, {cwd, timeout, on_stdout}) -> handle|nil, err,
--                    limits = { jq = 2 }, default_limit = 1 }
--   handle: running() -> bool, result() -> { ok, code } (after it stopped),
--           kill(), pid
--   job = jobs:submit{ kind, argv, cwd, timeout, front, on_line(line), on_done(res) }
--   res = { ok, code, err, killed }
--
-- tick() starts queued jobs and notices finished ones; drain(has_time) delivers
-- lines (and on_done once a job's lines are all delivered). A finished process
-- gets one extra tick before it is closed so that output still in flight is
-- not lost.
local dir = debug.getinfo(1, "S").source:match("^@?(.*/)") or "./"
local linebuf = dofile(dir .. "linebuf.lua")

local M = {}
M.__index = M

function M.new(o)
	return setmetatable({
		spawn = o.spawn,
		limits = o.limits or {},
		default_limit = o.default_limit or 1,
		queued = {}, -- kind -> array of jobs
		running = {}, -- array of started jobs
		closing = {}, -- array of jobs whose process ended, lines may remain
		stopped = false,
		clock = o.clock,
		on_finish = o.on_finish, -- fn(job, ms, res): for the debug log
		on_slow = o.on_slow, -- fn(job, what, ms): a line/on_done callback that took >= slow_ms (debug)
		slow_ms = o.slow_ms or 4,
	}, M)
end

local function count(list, kind)
	local n = 0
	for _, j in ipairs(list) do
		if j.kind == kind then
			n = n + 1
		end
	end
	return n
end

function M:limit(kind)
	return self.limits[kind] or self.default_limit
end

function M:submit(spec)
	local job = {
		kind = spec.kind or "job",
		argv = spec.argv,
		cwd = spec.cwd,
		timeout = spec.timeout,
		on_line = spec.on_line,
		on_done = spec.on_done,
		buf = linebuf.new(),
		lines = {},
		head = 1,
		state = "queued",
		cancelled = false,
	}
	function job.cancel()
		job.cancelled = true
		if job.handle and job.state == "running" then
			pcall(job.handle.kill, job.handle)
		end
	end
	if self.stopped then
		job.state = "done"
		if job.on_done then
			job.on_done({ ok = false, killed = true })
		end
		return job
	end
	local q = self.queued[job.kind]
	if not q then
		q = {}
		self.queued[job.kind] = q
	end
	if spec.front then
		table.insert(q, 1, job)
	else
		q[#q + 1] = job
	end
	return job
end

local function start(self, job)
	local h, err = self.spawn(job.argv, {
		cwd = job.cwd,
		timeout = job.timeout,
		on_stdout = function(chunk)
			for _, line in ipairs(job.buf:feed(chunk)) do
				job.lines[#job.lines + 1] = line
			end
		end,
	})
	if not h then
		job.state = "closing"
		job.result = { ok = false, err = err or "spawn failed" }
		job.exited = true
		self.closing[#self.closing + 1] = job
		return
	end
	job.handle = h
	job.t0 = self.clock and self.clock() or nil
	job.state = "running"
	self.running[#self.running + 1] = job
end

--- Starts what fits (at most max_starts jobs, default 1: starting a process
--- takes a few milliseconds) and notices finished processes. Call every turn.
function M:tick(max_starts)
	if self.stopped then
		return
	end
	local starts = max_starts or 1
	-- finished processes: wait one more tick for trailing output
	local still = {}
	for _, job in ipairs(self.running) do
		if job.handle:running() then
			still[#still + 1] = job
		elseif job.grace then
			local ok, res = pcall(job.handle.result, job.handle)
			job.result = ok and type(res) == "table" and res or { ok = false }
			job.exited = true
			job.state = "closing"
			self.closing[#self.closing + 1] = job
		else
			job.grace = true
			still[#still + 1] = job
		end
	end
	self.running = still
	-- start queued jobs
	for kind, q in pairs(self.queued) do
		local free = self:limit(kind) - count(self.running, kind)
		while free > 0 and #q > 0 and starts > 0 do
			local job = table.remove(q, 1)
			if job.cancelled then
				job.state = "done"
				if job.on_done then
					job.on_done({ ok = false, killed = true })
				end
			else
				start(self, job)
				free = free - 1
				starts = starts - 1
			end
		end
	end
end

--- Delivers queued lines while has_time() holds, then on_done for jobs whose
--- process ended and whose lines are all delivered. Returns the lines delivered.
function M:drain(has_time)
	local n = 0
	-- lines of running jobs, too: they are delivered as they come
	local function pump(job)
		while job.head <= #job.lines do
			if not has_time() then
				return false
			end
			local line = job.lines[job.head]
			job.lines[job.head] = false
			job.head = job.head + 1
			n = n + 1
			if job.on_line and not job.cancelled then
				local t0 = self.on_slow and self.clock()
				local ok, err = pcall(job.on_line, line)
				if t0 and (self.clock() - t0) * 1000 >= self.slow_ms then
					self.on_slow(job, "line", (self.clock() - t0) * 1000)
				end
				if not ok then
					job.error = tostring(err)
				end
			end
		end
		job.lines, job.head = {}, 1
		return true
	end
	for _, job in ipairs(self.running) do
		if not pump(job) then
			return n
		end
	end
	local left = {}
	for i, job in ipairs(self.closing) do
		if not job.flushed then
			job.flushed = true
			local rest = job.buf:flush()
			if rest then
				job.lines[#job.lines + 1] = rest
			end
		end
		if pump(job) then
			job.state = "done"
			local res = job.result or { ok = false }
			if job.cancelled then
				res = { ok = false, killed = true, code = res.code }
			elseif job.error then
				res = { ok = false, code = res.code, err = job.error }
			end
			if self.on_finish and job.t0 then
				pcall(self.on_finish, job, (self.clock() - job.t0) * 1000, res)
			end
			if job.on_done then
				local t0 = self.on_slow and self.clock()
				local ok, err = pcall(job.on_done, res)
				if not ok then
					self.last_error = tostring(err)
				end
				if t0 and (self.clock() - t0) * 1000 >= self.slow_ms then
					self.on_slow(job, "done", (self.clock() - t0) * 1000)
				end
			end
		else
			left[#left + 1] = job
			for j = i + 1, #self.closing do
				left[#left + 1] = self.closing[j]
			end
			break
		end
	end
	self.closing = left
	return n
end

--- Number of jobs of a kind that are queued or running (all kinds when nil).
function M:busy(kind)
	local n = 0
	for k, q in pairs(self.queued) do
		if kind == nil or k == kind then
			n = n + #q
		end
	end
	for _, list in ipairs({ self.running, self.closing }) do
		for _, j in ipairs(list) do
			if kind == nil or j.kind == kind then
				n = n + 1
			end
		end
	end
	return n
end

--- Kills everything in flight and drops the queue; later submits do nothing.
function M:kill_all()
	self.stopped = true
	for _, job in ipairs(self.running) do
		job.cancelled = true
		pcall(job.handle.kill, job.handle)
	end
	self.running, self.closing, self.queued = {}, {}, {}
end

--- Runs the scheduler until nothing is queued or running (for a synchronous
--- spawn, see sys.spawn_sync). A finished process needs a second tick before it
--- is closed, which the loop provides.
function M:run_idle()
	while self:busy() > 0 do
		self:tick(math.huge)
		self:drain(function()
			return true
		end)
	end
end

return M
