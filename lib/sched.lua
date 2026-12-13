-- PURE scheduling helpers for the dashboard. The clock is injected (a function
-- returning seconds), so all of it is testable without Rex.
local M = {}

-- Quiet window ----------------------------------------------------------------
--- Background work waits until `window` seconds passed since the last touch.
local Quiet = {}
Quiet.__index = Quiet

function M.quiet(clock, window)
	return setmetatable({ clock = clock, window = window, last = -math.huge }, Quiet)
end

function Quiet:touch()
	self.last = self.clock()
end

function Quiet:is_quiet()
	return self.clock() - self.last >= self.window
end

-- Debounce ----------------------------------------------------------------------
--- mark() says there is something to do; due() is true when there is and at
--- least `interval` seconds passed since the last done(). due(true) ignores the
--- interval (closing).
local Debounce = {}
Debounce.__index = Debounce

function M.debounce(clock, interval)
	return setmetatable({ clock = clock, interval = interval, dirty = false, last = -math.huge }, Debounce)
end

function Debounce:mark()
	self.dirty = true
end

function Debounce:due(force)
	if not self.dirty then
		return false
	end
	return force == true or self.clock() - self.last >= self.interval
end

function Debounce:done()
	self.dirty = false
	self.last = self.clock()
end

-- Generations ----------------------------------------------------------------------
--- A counter; derived values recompute only when a counter they depend on moved.
local Gen = {}
Gen.__index = Gen

function M.gen()
	return setmetatable({ n = 0 }, Gen)
end

function Gen:bump()
	self.n = self.n + 1
end

local Derived = {}
Derived.__index = Derived

--- deps: array of gens. fn runs from update() when any dep changed since the
--- last run (or never ran). min_interval (seconds, optional) delays a rerun.
function M.derived(deps, fn, clock, min_interval)
	return setmetatable({ deps = deps, fn = fn, seen = {}, clock = clock, min_interval = min_interval or 0, last = -math.huge, runs = 0 }, Derived)
end

function Derived:stale()
	for i, g in ipairs(self.deps) do
		if self.seen[i] ~= g.n then
			return true
		end
	end
	return false
end

--- Runs fn when stale (and the minimum interval passed, unless force). Returns true when it ran.
function Derived:update(force)
	if not self:stale() then
		return false
	end
	if not force and self.clock and self.clock() - self.last < self.min_interval then
		return false
	end
	for i, g in ipairs(self.deps) do
		self.seen[i] = g.n
	end
	self.last = self.clock and self.clock() or 0
	self.runs = self.runs + 1
	self.fn()
	return true
end

-- Work queue ------------------------------------------------------------------------
--- Small units of work run between key reads. run(has_time) runs units in
--- order until the queue is empty or has_time() is false (checked before each
--- unit, so a unit is never cut). Errors in a unit go to on_error.
local Queue = {}
Queue.__index = Queue

function M.queue(on_error)
	return setmetatable({ items = {}, head = 1, on_error = on_error }, Queue)
end

function Queue:push(fn)
	self.items[#self.items + 1] = fn
end

function Queue:size()
	return #self.items - self.head + 1
end

function Queue:run(has_time)
	local n = 0
	while self.head <= #self.items and has_time() do
		local fn = self.items[self.head]
		self.items[self.head] = false
		self.head = self.head + 1
		n = n + 1
		local ok, err = pcall(fn)
		if not ok and self.on_error then
			self.on_error(tostring(err))
		end
	end
	if self.head > #self.items then
		self.items, self.head = {}, 1
	end
	return n
end

return M
