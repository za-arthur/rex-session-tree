-- Incremental scanner for Claude Code transcripts. One `find ... stat` call
-- lists every file with size and mtime; only files that grew are read, from the
-- byte after the last complete line, through lib/project.jq. A file that
-- shrank is parsed again from byte 0. Nothing here prints message contents.
local dir = debug.getinfo(1, "S").source:match("^@?(.*/)") or "./"
local sys = dofile(dir .. "sys.lua")
local json = dofile(dir .. "json.lua")

local M = {}
M.__index = M

local PROJECT_JQ = dir .. "project.jq"

--- opts.claude_dir, opts.exec (default sys.exec)
function M.new(opts)
	opts = opts or {}
	return setmetatable({
		claude_dir = opts.claude_dir or (sys.home .. "/.claude"),
		exec = opts.exec or sys.exec,
		files = {}, -- path -> { size, offset, mtime, s = summary }
	}, M)
end

local function new_summary(id, path)
	return { id = id, path = path, cwds = {}, n = 0 }
end

local function nonempty(s)
	if type(s) == "string" and s ~= "" then
		return s
	end
end

local message_types = { user = true, assistant = true, system = true, attachment = true }

local function fold(s, r)
	local t = r.type
	if message_types[t] then
		if r.isSidechain then
			return
		end
		s.n = s.n + 1
		local ts = nonempty(r.timestamp)
		if ts and (not s.last_ts or ts > s.last_ts) then
			s.last_ts = ts
		end
		local cwd = nonempty(r.cwd)
		if cwd then
			local c = s.cwds[cwd]
			if not c or not ts or ts >= c[1] then
				s.cwds[cwd] = { ts or "", nonempty(r.gitBranch) or "" }
			end
		end
		if type(r.forkedFrom) == "table" and nonempty(r.forkedFrom.sessionId) then
			s.fork_parent = r.forkedFrom.sessionId
			s.fork_point = nonempty(r.forkedFrom.messageUuid)
		end
		if r.isPrompt then
			local sn = nonempty(r.snippet)
			if sn then
				if not r.forkedFrom then
					s.first_own = s.first_own or sn
				end
				s.first_any = s.first_any or sn
			end
		end
	elseif t == "custom-title" then
		s.custom = nonempty(r.customTitle) or s.custom
	elseif t == "ai-title" then
		s.ai = nonempty(r.aiTitle) or s.ai
	elseif t == "last-prompt" then
		s.last_prompt = nonempty(r.snippet) or s.last_prompt
		s.leaf = nonempty(r.leafUuid) or s.leaf
	elseif t == "continued-in" then
		s.continued_in = nonempty(r.continuedInSessionId) or s.continued_in
	elseif t == "fork-context-ref" then
		s.ctx_parent = nonempty(r.parentSessionId) or s.ctx_parent
	end
	-- Unknown types are ignored.
end
M._fold = fold

--- Absolute end offset (exclusive) of the last complete line within
--- [offset, size), or nil when there is none.
local function complete_end(path, offset, size)
	local f = io.open(path, "rb")
	if not f then
		return nil
	end
	local chunk = 65536
	local stop = size
	while stop > offset do
		local start = math.max(offset, stop - chunk)
		f:seek("set", start)
		local data = f:read(stop - start) or ""
		local i = #data
		while i > 0 do
			if data:byte(i) == 10 then
				f:close()
				return start + i
			end
			i = i - 1
		end
		stop = start
	end
	f:close()
	return nil
end

--- Plain-data snapshot of the scan state, so a restart does not rescan from 0.
function M:dump()
	return { version = 1, claude_dir = self.claude_dir, files = self.files }
end

--- Restores a snapshot made by dump(); ignores anything of another version.
function M:load(data)
	if type(data) ~= "table" or data.version ~= 1 or data.claude_dir ~= self.claude_dir or type(data.files) ~= "table" then
		return false
	end
	for path, e in pairs(data.files) do
		if type(e) == "table" and type(e.s) == "table" and tonumber(e.offset) and tonumber(e.size) then
			e.s.cwds = type(e.s.cwds) == "table" and e.s.cwds or {}
			self.files[path] = e
		end
	end
	return true
end

--- Lists transcripts: path -> { size, mtime }. One find+stat call.
function M:list()
	local r = self.exec({
		"find",
		self.claude_dir .. "/projects",
		"-mindepth", "2", "-maxdepth", "2",
		"-name", "*.jsonl",
		"-not", "-name", "*.orphaned-*",
		"-exec", "stat", "-f", "%z %m %N", "{}", "+",
	}, { timeout = 30 })
	local out = {}
	if not r then
		return out
	end
	for size, mtime, path in r.stdout:gmatch("(%d+) (%d+) ([^\n]+)") do
		out[path] = { size = tonumber(size), mtime = tonumber(mtime) }
	end
	return out
end

local SCRIPT = 'tail -c +"$2" -- "$1" | head -c "$3" | jq -R -c -f "$4"'

local function parse_chunk(self, entry, path, from, to)
	local r = self.exec({ "/bin/sh", "-c", SCRIPT, "sh", path, tostring(from + 1), tostring(to - from), PROJECT_JQ }, { timeout = 60 })
	if not r then
		return
	end
	for line in r.stdout:gmatch("[^\n]+") do
		local rec = json.decode(line)
		if type(rec) == "table" then
			fold(entry.s, rec)
		end
	end
end

--- Reads whatever changed. budget (bytes) limits the work of one call; the
--- rest is picked up by the next call. Returns true when anything changed.
function M:scan(budget)
	local listed = self:list()
	local changed = false
	for path in pairs(self.files) do
		if not listed[path] then
			self.files[path] = nil
			changed = true
		end
	end
	local work = {}
	for path, st in pairs(listed) do
		local e = self.files[path]
		if not e or st.size ~= e.size then
			work[#work + 1] = { path = path, st = st }
		elseif st.mtime ~= e.mtime then
			e.mtime = st.mtime
			changed = true
		end
	end
	table.sort(work, function(a, b)
		if a.st.mtime ~= b.st.mtime then
			return a.st.mtime > b.st.mtime
		end
		return a.path < b.path
	end)
	local spent = 0
	for _, w in ipairs(work) do
		if budget and spent >= budget then
			break
		end
		local path, st = w.path, w.st
		local e = self.files[path]
		if e and st.size < e.offset then
			e = nil -- the file shrank: start over
		end
		if not e then
			local id = path:match("([^/]+)%.jsonl$")
			e = { offset = 0, s = new_summary(id, path) }
			self.files[path] = e
		end
		local stop = complete_end(path, e.offset, st.size)
		if stop and stop > e.offset then
			parse_chunk(self, e, path, e.offset, stop)
			spent = spent + (stop - e.offset)
			e.offset = stop
		end
		e.size, e.mtime = st.size, st.mtime
		changed = true
	end
	self.pending = #work > 0 and (budget ~= nil and spent >= budget)
	return changed
end

local function last_cwd(s)
	local best, bt
	for cwd, c in pairs(s.cwds) do
		if not bt or c[1] > bt or (c[1] == bt and cwd < best) then
			best, bt = cwd, c[1]
		end
	end
	return best
end

--- Summaries as plain data (id -> summary), the shape lib/tree.lua reads and
--- index.json stores. A session id found in two folders is merged.
function M:export()
	local out = {}
	for path, e in pairs(self.files) do
		local s = e.s
		local cur = {
			id = s.id,
			custom = s.custom,
			ai = s.ai,
			last_prompt = s.last_prompt,
			first = s.first_own or s.first_any,
			last_ts = s.last_ts,
			mtime = e.mtime,
			fork_parent = s.fork_parent,
			fork_point = s.fork_point,
			cwds = s.cwds,
			last_cwd = last_cwd(s),
			continued_in = s.continued_in,
		}
		local prev = out[s.id]
		if not prev then
			out[s.id] = cur
		else
			local keep, other = cur, prev
			if (prev.last_ts or "") > (cur.last_ts or "") then
				keep, other = prev, cur
			end
			for cwd, c in pairs(other.cwds) do
				if not keep.cwds[cwd] then
					keep.cwds[cwd] = c
				end
			end
			out[s.id] = keep
		end
	end
	return out
end

return M
