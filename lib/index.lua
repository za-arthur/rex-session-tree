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
-- The index is kept per Claude project folder (its "slug"): a scan can be
-- limited to some slugs (opts.slugs), dump_shard/load_shard save and restore
-- one slug, and dirty[slug] says which ones changed since clear_dirty.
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
		dirty = {}, -- slug -> true: changed since the last clear_dirty
		loaded = {}, -- slug -> true: load_shard was called
	}, M)
end

--- Project folder of a transcript or subagent meta path.
local function slug_of(path)
	return tostring(path):match("/projects/([^/]+)/")
end
M.slug_of = slug_of

local function touch(self, path)
	local slug = slug_of(path)
	if slug then
		self.dirty[slug] = true
	end
end

--- Slugs changed since the last clear_dirty (sorted).
function M:dirty_slugs()
	local out = {}
	for slug in pairs(self.dirty) do
		out[#out + 1] = slug
	end
	table.sort(out)
	return out
end

function M:clear_dirty(slug)
	self.dirty[slug] = nil
end

--- Slugs that have at least one transcript in the index (slug -> count).
function M:slug_counts()
	local out = {}
	for path in pairs(self.files) do
		local slug = slug_of(path)
		if slug then
			out[slug] = (out[slug] or 0) + 1
		end
	end
	return out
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

M.VERSION = 3

--- Plain-data snapshot of the scan state (of one slug when given), so a
--- restart does not rescan from 0. Agents (subagent metas) are included.
function M:dump(slug)
	local files, agents = {}, {}
	for path, e in pairs(self.files) do
		if not slug or slug_of(path) == slug then
			files[path] = { size = e.size, offset = e.offset, mtime = e.mtime, s = e.s }
		end
	end
	for path, e in pairs(self.agents) do
		if not slug or slug_of(path) == slug then
			agents[path] = e
		end
	end
	return { version = M.VERSION, claude_dir = self.claude_dir, slug = slug, files = files, agents = agents }
end

--- Restores a snapshot made by dump(); ignores anything of another version.
--- With a slug, only entries of that folder are taken, and none that the
--- index already has (what is in memory is newer). Does not mark dirty.
function M:load(data, slug)
	if type(data) ~= "table" or data.version ~= M.VERSION or data.claude_dir ~= self.claude_dir or type(data.files) ~= "table" then
		return false
	end
	if slug and data.slug ~= slug then
		return false
	end
	for path, e in pairs(data.files) do
		if type(e) == "table" and type(e.s) == "table" and tonumber(e.offset) and tonumber(e.size) and (not slug or slug_of(path) == slug) and not self.files[path] then
			e.s.cwds = type(e.s.cwds) == "table" and e.s.cwds or {}
			e.s.kids = type(e.s.kids) == "table" and e.s.kids or {}
			self.files[path] = e
		end
	end
	for path, e in pairs(type(data.agents) == "table" and data.agents or {}) do
		if type(e) == "table" and type(e.a) == "table" and type(e.sid) == "string" and (not slug or slug_of(path) == slug) and not self.agents[path] then
			self.agents[path] = e
		end
	end
	if slug then
		self.loaded[slug] = true
	end
	return true
end

--- Roots of a listing: the projects folder, or the folders of the given slugs
--- (a list), in which case the depths are those inside a folder.
local function roots_of(self, slugs)
	if not slugs then
		return { self.claude_dir .. "/projects" }, 0
	end
	local r = {}
	for i, slug in ipairs(slugs) do
		r[i] = self.claude_dir .. "/projects/" .. slug
	end
	return r, -1
end

local function files_argv(self, slugs)
	local roots, d = roots_of(self, slugs)
	local argv = { "find" }
	for _, r in ipairs(roots) do
		argv[#argv + 1] = r
	end
	for _, a in ipairs({
		"-mindepth", tostring(2 + d), "-maxdepth", tostring(2 + d),
		"-name", "*.jsonl",
		"-not", "-name", "*.orphaned-*",
		"-exec", "stat", "-f", "%z %m %N", "{}", "+",
	}) do
		argv[#argv + 1] = a
	end
	return argv
end

local function agents_argv(self, slugs)
	local roots, d = roots_of(self, slugs)
	local argv = { "find" }
	for _, r in ipairs(roots) do
		argv[#argv + 1] = r
	end
	for _, a in ipairs({
		"-mindepth", tostring(4 + d), "-maxdepth", tostring(4 + d),
		"-path", "*/subagents/agent-*.meta.json",
		"-exec", "stat", "-f", "%z %m %N", "{}", "+",
	}) do
		argv[#argv + 1] = a
	end
	return argv
end

M._files_argv = files_argv

--- opts.slugs (a list) -> set of slugs, or nil for everything.
local function scope_of(opts)
	if not (opts and opts.slugs) then
		return nil
	end
	local set = {}
	for _, slug in ipairs(opts.slugs) do
		set[slug] = true
	end
	return set
end

--- One line of `stat -f "%z %m %N"` -> path, { size, mtime } (nil for others).
local function parse_stat_line(line)
	local size, mtime, path = line:match("^(%d+) (%d+) (.+)$")
	if size then
		return path, { size = tonumber(size), mtime = tonumber(mtime) }
	end
end
M._parse_stat_line = parse_stat_line

local function parse_listing(text)
	local out = {}
	for line in text:gmatch("[^\n]+") do
		local path, st = parse_stat_line(line)
		if path then
			out[path] = st
		end
	end
	return out
end

--- Lists transcripts: path -> { size, mtime }. One find+stat call.
function M:list(slugs)
	if slugs and #slugs == 0 then
		return {}
	end
	local r = self.exec(files_argv(self, slugs), { timeout = 30 })
	return r and parse_listing(r.stdout) or {}
end

--- Lists subagent meta files: path -> { size, mtime }.
function M:list_agents(slugs)
	if slugs and #slugs == 0 then
		return {}
	end
	local r = self.exec(agents_argv(self, slugs), { timeout = 30 })
	return r and parse_listing(r.stdout) or {}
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
--- Forgets vanished metas; returns whether that changed anything, and the
--- list of { path, st } whose meta is new or changed.
local function plan_agents(self, listed, scope)
	local changed = false
	for path in pairs(self.agents) do
		if not listed[path] and (not scope or scope[slug_of(path)]) then
			self.agents[path] = nil
			touch(self, path)
			changed = true
		end
	end
	local todo = {}
	for path, st in pairs(listed) do
		local e = self.agents[path]
		if not e or e.size ~= st.size or e.mtime ~= st.mtime then
			todo[#todo + 1] = { path = path, st = st }
		end
	end
	return changed, todo
end

local function read_agent_into(self, w)
	local sid, a = read_agent(self, w.path)
	if sid then
		self.agents[w.path] = { size = w.st.size, mtime = w.st.mtime, sid = sid, a = a }
		touch(self, w.path)
		return true
	end
	return false
end

local function apply_agents(self, listed, scope)
	local changed, todo = plan_agents(self, listed, scope)
	for _, w in ipairs(todo) do
		if read_agent_into(self, w) then
			changed = true
		end
	end
	return changed
end

local function scan_agents(self, slugs, scope)
	return apply_agents(self, self:list_agents(slugs), scope)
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
--- opts.filter(path) -> bool limits the files read to those it accepts (the
--- dashboard reads a repo's project folders first).
--- Compares a listing with what is indexed: forgets vanished files, notes
--- mtime-only changes, and returns the files to read (newest first), plus
--- whether the index changed. opts.filter(path) limits the files read.
local function plan(self, listed, opts)
	local changed = false
	local scope = scope_of(opts)
	for path in pairs(self.files) do
		if not listed[path] and (not scope or scope[slug_of(path)]) then
			self.files[path] = nil
			touch(self, path)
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
			touch(self, path)
			changed = true
		end
	end
	if opts and opts.filter then
		local kept = {}
		for _, w in ipairs(work) do
			if opts.filter(w.path) then
				kept[#kept + 1] = w
			end
		end
		work = kept
	end
	table.sort(work, function(a, b)
		if a.st.mtime ~= b.st.mtime then
			return a.st.mtime > b.st.mtime
		end
		return a.path < b.path
	end)
	return work, changed
end

function M:scan(budget, opts)
	local listed = self:list(opts and opts.slugs)
	local work, changed = plan(self, listed, opts)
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
		touch(self, path)
		changed = true
	end
	self.pending = #work > 0 and (budget ~= nil and spent >= budget)
	if scan_agents(self, opts and opts.slugs, scope_of(opts)) then
		changed = true
	end
	return changed
end

-- Asynchronous scan ---------------------------------------------------------------
-- Same result as scan(), but every external command runs through a lib/jobs.lua
-- scheduler, so nothing blocks. A file is folded into a private copy of its
-- summary and swapped in when its job finished OK: partial results are never
-- visible and a failed or killed job leaves the entry as it was (the offset
-- only moves on success).

local function copy_summary(s)
	local c = {}
	for k, v in pairs(s) do
		c[k] = v
	end
	c.cwds = {}
	for k, v in pairs(s.cwds) do
		c.cwds[k] = v
	end
	c.kids = {}
	for k, list in pairs(s.kids) do
		local l = {}
		for i, x in ipairs(list) do
			l[i] = x
		end
		c.kids[k] = l
	end
	return c
end

local function jq_argv(path, from, to)
	return { "/bin/sh", "-c", SCRIPT, "sh", path, tostring(from + 1), tostring(to - from), PROJECT_JQ }
end

--- Reads the uuid -> parentUuid graph of [0, to) through jobs; cb(par|nil).
local function rebuild_graph_async(jobs, path, to, cb)
	local par = {}
	jobs:submit({
		kind = "jq",
		argv = jq_argv(path, 0, to),
		timeout = 120,
		on_line = function(line)
			local rec = json.decode(line)
			if type(rec) == "table" and message_types[rec.type] and not rec.isSidechain and nonempty(rec.uuid) then
				par[rec.uuid] = nonempty(rec.parentUuid) or ""
			end
		end,
		on_done = function(res)
			cb(res.ok and par or nil)
		end,
	})
end

--- Reads one changed file; cb(changed).
local function read_one_async(self, jobs, w, cb)
	local path, st = w.path, w.st
	local old = self.files[path]
	if old and st.size < old.offset then
		old = nil -- the file shrank: start over
	end
	local ne
	if old then
		ne = { offset = old.offset, size = old.size, mtime = old.mtime, s = copy_summary(old.s), par = old.par }
	else
		ne = { offset = 0, s = new_summary(path:match("([^/]+)%.jsonl$"), path) }
	end
	local stop = complete_end(path, ne.offset, st.size)
	if not stop or stop <= ne.offset then
		ne.size, ne.mtime = st.size, st.mtime
		touch(self, path)
		if old then
			old.size, old.mtime = st.size, st.mtime
		else
			self.files[path] = ne
		end
		return cb(true)
	end
	local from = ne.offset
	local tmp = (ne.par == nil and from == 0) and {} or nil
	local par = ne.par or tmp
	local function commit()
		ne.size, ne.mtime = st.size, st.mtime
		self.files[path] = ne
		touch(self, path)
		cb(true)
	end
	jobs:submit({
		kind = "jq",
		argv = jq_argv(path, from, stop),
		timeout = 120,
		on_line = function(line)
			local rec = json.decode(line)
			if type(rec) == "table" then
				fold(ne.s, rec, par)
			end
		end,
		on_done = function(res)
			if not res.ok then
				self.failed[path] = st.size
				return cb(false)
			end
			ne.offset = stop
			if not has_candidates(ne.s) then
				ne.par = nil
				return commit()
			elseif ne.par then
				return commit()
			elseif from == 0 then
				ne.par = tmp
				return commit()
			end
			rebuild_graph_async(jobs, path, stop, function(g)
				if not g then
					self.failed[path] = st.size
					return cb(false)
				end
				ne.par = g
				commit()
			end)
		end,
	})
end

--- Collects the lines of a find+stat command through jobs; cb(listed|nil).
local function list_async(jobs, argv, cb, tolerant)
	local out = {}
	jobs:submit({
		kind = "find",
		argv = argv,
		timeout = 30,
		on_line = function(line)
			local path, st = parse_stat_line(line)
			if path then
				out[path] = st
			end
		end,
		on_done = function(res)
			-- find exits 1 when a root folder is gone; the rest was listed
			cb((res.ok or (tolerant and res.code == 1 and not res.killed)) and out or nil)
		end,
	})
end

--- Which transcripts do these folders hold? Lists them (one find+stat, no
--- reading): cb({ slug -> { sessionId... } } | nil). Indexes nothing.
function M:list_slugs_async(jobs, slugs, cb)
	if #slugs == 0 then
		return cb({})
	end
	list_async(jobs, files_argv(self, slugs), function(listed)
		if not listed then
			return cb(nil)
		end
		local out = {}
		for _, slug in ipairs(slugs) do
			out[slug] = {}
		end
		for path in pairs(listed) do
			local slug, id = path:match("/projects/([^/]+)/([^/]+)%.jsonl$")
			if slug and out[slug] then
				table.insert(out[slug], id)
			end
		end
		cb(out)
	end, true)
end

local AGENTS_PER_UNIT = 8

--- Non-blocking scan(). jobs: a lib/jobs.lua scheduler. opts: filter(path),
--- parallel (files read at once, default 2), queue (units of small work go there), on_change() after every file or
--- agent change. done(changed, ok) runs when it is over (ok = false when the
--- listing failed or was cancelled).
function M:scan_async(jobs, opts, done)
	opts = opts or {}
	local slugs = opts.slugs
	local scope = scope_of(opts)
	if slugs and #slugs == 0 then
		return done(false, true)
	end
	self.failed = self.failed or {}
	local parallel = opts.parallel or 2
	local changed = false
	local function note(ch)
		if ch then
			changed = true
			if opts.on_change then
				opts.on_change()
			end
		end
	end
	local function agents_phase()
		list_async(jobs, agents_argv(self, slugs), function(listed)
			if not listed then
				return done(changed, false)
			end
			local ch, todo = plan_agents(self, listed, scope)
			note(ch)
			-- The small meta files are read AGENTS_PER_UNIT at a time, as units of
			-- opts.queue (a lib/sched.lua queue) when given, so no turn is long.
			local pos = 1
			local function unit()
				local any = false
				for _ = 1, AGENTS_PER_UNIT do
					local w = todo[pos]
					if not w then
						break
					end
					pos = pos + 1
					any = read_agent_into(self, w) or any
				end
				note(any)
				if pos <= #todo then
					if opts.queue then
						opts.queue:push(unit)
					else
						unit()
					end
				else
					done(changed, true)
				end
			end
			unit()
		end, slugs ~= nil)
	end
	list_async(jobs, files_argv(self, slugs), function(listed)
		if not listed then
			return done(false, false)
		end
		local work, ch = plan(self, listed, opts)
		note(ch)
		for path, size in pairs(self.failed) do
			if not listed[path] or listed[path].size ~= size then
				self.failed[path] = nil
			end
		end
		local kept = {}
		for _, w in ipairs(work) do
			if self.failed[w.path] ~= w.st.size then
				kept[#kept + 1] = w
			end
		end
		work = kept
		local i, inflight, finished = 1, 0, false
		local function launch()
			while inflight < parallel and i <= #work do
				local w = work[i]
				i = i + 1
				inflight = inflight + 1
				read_one_async(self, jobs, w, function(c)
					inflight = inflight - 1
					note(c)
					launch()
				end)
			end
			if inflight == 0 and i > #work and not finished then
				finished = true
				agents_phase()
			end
		end
		launch()
	end, slugs ~= nil)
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
--- the index cache stores. A session id found in two folders is merged.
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
