-- Live Claude Code sessions: ~/.claude/sessions/<pid>.json (never the *.key
-- files), checked against the process table so a recycled pid is not taken for
-- the session. procStart is written in UTC while `ps -o lstart=` prints local
-- time, so ps runs with TZ=UTC for the comparison.
local dir = debug.getinfo(1, "S").source:match("^@?(.*/)") or "./"
local sys = dofile(dir .. "sys.lua")
local json = dofile(dir .. "json.lua")

local M = {}

local function norm(s)
	return (tostring(s or ""):gsub("%s+", " "):gsub("^ ", ""):gsub(" $", ""))
end
M._norm = norm

--- Returns sessionId -> { pid, status, kind, cwd, name, state } where state is
--- "busy" or "idle". opts.claude_dir, opts.exec.
function M.read(opts)
	opts = opts or {}
	local exec = opts.exec or sys.exec
	local sdir = (opts.claude_dir or (sys.home .. "/.claude")) .. "/sessions"
	local listing = exec({ "ls", "-1", sdir })
	local found, pids = {}, {}
	if listing and listing.stdout then
		for name in listing.stdout:gmatch("[^\n]+") do
			-- Only <pid>.json; <pid>.<hash>.key files are never opened.
			local pid = name:match("^(%d+)%.json$")
			if pid and tonumber(pid) <= 99999 then
				local text = (opts.read_file or sys.read_file)(sdir .. "/" .. name)
				local s = text and json.decode(text)
				if type(s) == "table" and s.sessionId and tonumber(s.pid) == tonumber(pid) then
					found[#found + 1] = s
					pids[#pids + 1] = pid
				end
			end
		end
	end
	if #found == 0 then
		return {}
	end
	local ps = exec({ "env", "TZ=UTC", "ps", "-o", "pid=,lstart=", "-p", table.concat(pids, ",") })
	local started = {}
	for line in ((ps and ps.stdout) or ""):gmatch("[^\n]+") do
		local pid, lstart = line:match("^%s*(%d+)%s+(.-)%s*$")
		if pid then
			started[tonumber(pid)] = norm(lstart)
		end
	end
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
