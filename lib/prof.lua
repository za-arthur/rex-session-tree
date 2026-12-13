-- Optional timing log for the dashboard (debug=1). Everything is a no-op unless
-- enabled. Lines go to <state dir>/dashboard-debug.log as
--     <seconds> <kind> <name> <ms>
-- kinds: P phase (a timed piece of work), K key-to-paint, G loop gap (time
-- between two polls of the keyboard), S one-off note. Never message contents.
-- os.clock under Rex is wall-clock with sub-millisecond resolution.
-- One shared instance per script, however many files dofile this one.
local M = rawget(_G, "__rst_prof")
if M then
	return M
end
M = { enabled = false }
_G.__rst_prof = M
local f

function M.init(enabled, path)
	M.enabled = enabled and true or false
	if M.enabled and path then
		f = io.open(path, "a")
	end
	if f then
		f:write(string.format("%.4f S start wall=%d\n", os.clock(), os.time()))
		f:flush()
	end
end

function M.now()
	return os.clock()
end

local function emit(kind, name, ms)
	if f then
		f:write(string.format("%.4f %s %s %.3f\n", os.clock(), kind, name, ms))
		f:flush()
	end
end

--- Records a phase that took ms.
function M.add(name, ms)
	if M.enabled and ms >= 0.2 then
		emit("P", name, ms)
	end
end

--- Starts a stopwatch; pass the result to M.stop(name, t0).
function M.start()
	return M.enabled and os.clock() or 0
end

function M.stop(name, t0)
	if M.enabled then
		emit("P", name, (os.clock() - t0) * 1000)
	end
end

--- Wraps fn so its duration is logged under name.
function M.wrap(name, fn)
	return function(...)
		if not M.enabled then
			return fn(...)
		end
		local t0 = os.clock()
		local a, b, c, d = fn(...)
		emit("P", name, (os.clock() - t0) * 1000)
		return a, b, c, d
	end
end

function M.key(ms)
	if M.enabled then
		emit("K", "key", ms)
	end
end

function M.gap(ms)
	if M.enabled then
		emit("G", "gap", ms)
	end
end

function M.note(text)
	if M.enabled and f then
		f:write(string.format("%.4f S %s\n", os.clock(), text))
		f:flush()
	end
end

return M
