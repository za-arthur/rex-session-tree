-- The Rex side of lib/jobs.lua: starts a command with rex.exec.start and
-- adapts the handle. Only usable inside Rex. Output arrives through the
-- timers' turns (the script must not block in rex.sleep/rex.wait to receive it).
local M = {}

--- spawn(argv, { cwd, timeout, on_stdout }) -> handle | nil, err
function M.spawn(argv, o)
	local h, err = rex.exec.start(argv, {
		cwd = o.cwd,
		timeout = o.timeout or 60,
		stdout = o.on_stdout,
		stderr = false,
	})
	if not h then
		return nil, err
	end
	return {
		pid = h.pid,
		running = function()
			return h:running()
		end,
		result = function()
			-- running() is already false, so this returns at once; wait(0) would
			-- report "timeout" for a command that just ended.
			local r = h:wait(0.05)
			return r and { ok = r.ok, code = r.code } or { ok = false }
		end,
		kill = function()
			h:kill()
		end,
	}
end

return M
