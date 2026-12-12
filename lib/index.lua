-- Incremental scanner for Claude Code transcripts. One `find ... stat` call
-- lists every file with size and mtime; only files that grew are read, from the
-- byte after the last complete line, through lib/project.jq. A file that
-- shrank is parsed again from byte 0. Nothing here prints message contents.
-- Subagents are indexed from their small agent-<id>.meta.json files only, and
-- re-read only when the file's size or mtime changed.
-- Rewind branches: per transcript the real user prompts are kept by parent
-- (kids). Only a transcript with a parent that has two or more of them keeps a
-- uuid -> parentUuid graph in memory (never persisted; rebuilt from byte 0 when
-- missing), so the active path to the leaf can be walked at export time.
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
		read_file = opts.read_file or sys.read_file,
		files = {}, -- path -> { size, offset, mtime, s = summary, par? = graph }
		agents = {}, -- meta path -> { size, mtime, sid, a = agent }
	}, M)
end

local function new_summary(id, path)
	return { id = id, path = path, cwds = {}, n = 0, kids = {} }
end

local function nonempty(s)
	if type(s) == "string" and s ~= "" then
		return s
	end
end

local message_types = { user = true, assistant = true, system = true, attachment = true }

local function fold(s, r, par)
	local t = r.type
	if message_types[t] then
		if r.isSidechain then
			return
		end
		s.n = s.n + 1
		if nonempty(r.uuid) then
			s.last_uuid = r.uuid
			if par then
				par[r.uuid] = nonempty(r.parentUuid) or ""
			end
		end
		if nonempty(r.timestamp) and not s.first_ts then
			s.first_ts = r.timestamp
		end
		if r.realPrompt and nonempty(r.uuid) then
			local pk = nonempty(r.parentUuid) or ""
			local list = s.kids[pk]
			if not list then
				list = {}
				s.kids[pk] = list
			end
			local dup = false
			for _, k in ipairs(list) do
				dup = dup or k.u == r.uuid
			end
			if not dup then
				list[#list + 1] = { u = r.uuid, ts = nonempty(r.timestamp) or "", sn = (nonempty(r.rsnip) or ""):sub(1, 40) }
			end
		end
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
	local files = {}
	for path, e in pairs(self.files) do
		files[path] = { size = e.size, offset = e.offset, mtime = e.mtime, s = e.s }
	end
	return { version = 2, claude_dir = self.claude_dir, files = files }
end

--- Restores a snapshot made by dump(); ignores anything of another version.
function M:load(data)
	if type(data) ~= "table" or data.version ~= 2 or data.claude_dir ~= self.claude_dir or type(data.files) ~= "table" then
		return false
	end
	for path, e in pairs(data.files) do
		if type(e) == "table" and type(e.s) == "table" and tonumber(e.offset) and tonumber(e.size) then
			e.s.cwds = type(e.s.cwds) == "table" and e.s.cwds or {}
			e.s.kids = type(e.s.kids) == "table" and e.s.kids or {}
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

--- Lists subagent meta files: path -> { size, mtime }.
function M:list_agents()
	local r = self.exec({
		"find",
		self.claude_dir .. "/projects",
		"-mindepth", "4", "-maxdepth", "4",
		"-path", "*/subagents/agent-*.meta.json",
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

local function read_agent(self, path)
	local sid, aid = path:match("/([^/]+)/subagents/agent%-([^/]+)%.meta%.json$")
	if not sid then
		return nil
	end
	local text = self.read_file(path)
	local m = text and json.decode(text)
	if type(m) ~= "table" then
		m = {}
	end
	local function str(v, n)
		return type(v) == "string" and v:gsub("[%c]+", " "):sub(1, n) or ""
	end
	return sid, {
		id = aid,
		type = str(m.agentType, 40),
		desc = str(m.description, 120),
		finished = m.finished == true,
		depth = tonumber(m.spawnDepth),
	}
end

--- Incremental: only metas that are new or changed are read.
local function scan_agents(self)
	local listed = self:list_agents()
	local changed = false
	for path in pairs(self.agents) do
		if not listed[path] then
			self.agents[path] = nil
			changed = true
		end
	end
	for path, st in pairs(listed) do
		local e = self.agents[path]
		if not e or e.size ~= st.size or e.mtime ~= st.mtime then
			local sid, a = read_agent(self, path)
			if sid then
				self.agents[path] = { size = st.size, mtime = st.mtime, sid = sid, a = a }
				changed = true
			end
		end
	end
	return changed
end

local SCRIPT = 'tail -c +"$2" -- "$1" | head -c "$3" | jq -R -c -f "$4"'

local function parse_chunk(self, entry, path, from, to, par)
	local r = self.exec({ "/bin/sh", "-c", SCRIPT, "sh", path, tostring(from + 1), tostring(to - from), PROJECT_JQ }, { timeout = 60 })
	if not r then
		return
	end
	for line in r.stdout:gmatch("[^\n]+") do
		local rec = json.decode(line)
		if type(rec) == "table" then
			fold(entry.s, rec, par)
		end
	end
end

local function has_candidates(s)
	for _, list in pairs(s.kids) do
		if #list >= 2 then
			return true
		end
	end
	return false
end

--- Reads the uuid -> parentUuid graph of [0, to) into a new table.
local function rebuild_graph(self, path, to)
	local par = {}
	local r = self.exec({ "/bin/sh", "-c", SCRIPT, "sh", path, "1", tostring(to), PROJECT_JQ }, { timeout = 120 })
	for line in ((r and r.stdout) or ""):gmatch("[^\n]+") do
		local rec = json.decode(line)
		if type(rec) == "table" and message_types[rec.type] and not rec.isSidechain and nonempty(rec.uuid) then
			par[rec.uuid] = nonempty(rec.parentUuid) or ""
		end
	end
	return par
end

--- Keeps the graph only while the file has a branch candidate.
local function settle_graph(self, e, path, from, tmp)
	if not has_candidates(e.s) then
		e.par = nil
	elseif not e.par then
		e.par = (from == 0 and tmp) or rebuild_graph(self, path, e.offset)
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
			local from = e.offset
			local tmp = (e.par == nil and from == 0) and {} or nil
			parse_chunk(self, e, path, from, stop, e.par or tmp)
			spent = spent + (stop - from)
			e.offset = stop
			settle_graph(self, e, path, from, tmp)
		end
		e.size, e.mtime = st.size, st.mtime
		changed = true
	end
	self.pending = #work > 0 and (budget ~= nil and spent >= budget)
	if scan_agents(self) then
		changed = true
	end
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
local function branches_of(e)
	local s = e.s
	if not e.par then
		return nil
	end
	local leaf = s.leaf or s.last_uuid
	local path, cur, guard = {}, leaf, 0
	while cur and guard < 1000000 do
		guard = guard + 1
		if path[cur] then
			break
		end
		path[cur] = true
		local p = e.par[cur]
		if p == nil then
			break
		elseif p == "" then
			path[""] = true
			break
		end
		cur = p
	end
	local out = {}
	for parent, list in pairs(s.kids) do
		if #list >= 2 and path[parent] then
			for _, k in ipairs(list) do
				if not path[k.u] then
					out[#out + 1] = { uuid = k.u, ts = k.ts, snip = k.sn, parent = parent }
				end
			end
		end
	end
	table.sort(out, function(a, b)
		if a.ts ~= b.ts then
			return a.ts < b.ts
		end
		return a.uuid < b.uuid
	end)
	return #out > 0 and out or nil
end

function M:export()
	local out = {}
	local agents = {}
	for _, e in pairs(self.agents) do
		agents[e.sid] = agents[e.sid] or {}
		table.insert(agents[e.sid], e.a)
	end
	for _, list in pairs(agents) do
		table.sort(list, function(a, b)
			return a.id < b.id
		end)
	end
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
			n = s.n,
			first_ts = s.first_ts,
			branches = branches_of(e),
			agents = agents[s.id],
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
