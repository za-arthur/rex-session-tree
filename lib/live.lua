-- Live Claude Code sessions: ~/.claude/sessions/<pid>.json (never the *.key
-- files), checked against the process table so a recycled pid is not taken for
-- the session. procStart is written in UTC while `ps -o lstart=` prints local
-- time, so ps runs with TZ=UTC for the comparison.
local dir = debug.getinfo(1, "S").source:match("^@?(.*/)") or "./"
local json = dofile(dir .. "json.lua")

local M = {}

local function norm(s)
	return (tostring(s or ""):gsub("%s+", " "):gsub("^ ", ""):gsub(" $", ""))
end

--- The pid of a sessions-folder file name, only for <pid>.json; the
--- <pid>.<hash>.key files (and anything else) give nil and are never opened.
function M.pid_of_name(name)
	local pid = tostring(name):match("^(%d+)%.json$")
	if pid and tonumber(pid) <= 99999 then
		return pid
	end
end

--- Decoded sessions-file text -> the session table, or nil when it is not a
--- valid file of that pid.
function M.decode_file(pid, text)
	local s = text and json.decode(text)
	if type(s) == "table" and s.sessionId and tonumber(s.pid) == tonumber(pid) then
		return s
	end
end

--- Output of `ps -o pid=,lstart=` -> pid -> normalised start time.
function M.parse_ps(stdout)
	local started = {}
	for line in (stdout or ""):gmatch("[^\n]+") do
		local pid, lstart = line:match("^%s*(%d+)%s+(.-)%s*$")
		if pid then
			started[tonumber(pid)] = norm(lstart)
		end
	end
	return started
end

--- found: decoded session tables; started: from parse_ps. The pid-reuse guard
--- happens here: a session only counts when its process still started when the
--- file says.
function M.build(found, started)
	local out = {}
	for _, s in ipairs(found) do
		local actual = started[tonumber(s.pid)]
		if actual and (s.procStart == nil or norm(s.procStart) == actual) then
			out[s.sessionId] = {
				pid = tonumber(s.pid),
				status = s.status,
				kind = s.kind,
				cwd = s.cwd,
				name = s.name,
				waiting_for = s.waitingFor,
				state = s.status == "busy" and "busy" or "idle",
			}
		end
	end
	return out
end

M.PS_ARGV = { "env", "TZ=UTC", "ps", "-o", "pid=,lstart=", "-p" }

--- Adds block info to the live map. blocks: block_id -> { pids = set,
--- session_id, window_id }. A session with no block is live outside Rex (or a
--- background session) and gets state "ro".
function M.attach_blocks(live, blocks)
	local by_pid = {}
	for block_id, b in pairs(blocks) do
		for pid in pairs(b.pids or {}) do
			by_pid[pid] = { block_id = block_id, b = b }
		end
	end
	for _, l in pairs(live) do
		local hit = l.kind ~= "bg" and by_pid[l.pid]
		if hit then
			l.block_id, l.rex_session_id, l.window_id = hit.block_id, hit.b.session_id, hit.b.window_id
		else
			l.state = "ro"
			l.activity = l.status
		end
	end
	return live
end

return M
