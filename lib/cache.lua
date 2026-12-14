-- The index cache, split per Claude project folder (its "slug", the folder
-- name under ~/.claude/projects):
--   manifest.json        { version, claude_dir, sessions = { sessionId -> slug },
--                          slugs = { slug -> { repos = { repoKey... } } } }
--   projects/<name>.json one shard per slug: index:dump(slug) (offsets, sizes,
--                          summaries, subagent metas)
-- A popup reads the manifest and only the shards of its repo (plus, lazily,
-- the shard of a fork parent / continued-in target that lives in another
-- folder). Saving writes only the shards that changed and the manifest when
-- its content changed. Every file is written atomically; a shard is only
-- written by a popup that changed it, and the manifest is merged with what is
-- on disk right before writing (union; this process's own changes win per key).
-- No rex.* here; the store (lib/state.lua) does the file access.
local dir = debug.getinfo(1, "S").source:match("^@?(.*/)") or "./"
local index = dofile(dir .. "index.lua")
local sys = dofile(dir .. "sys.lua")

local M = {}
M.__index = M

M.VERSION = index.VERSION
M.MANIFEST = "manifest.json"
M.LEGACY = "index-cache.json"

--- store: a lib/state.lua store; opts.claude_dir, opts.fast (rex.json.encode
--- for shards and the manifest).
function M.new(store, opts)
	opts = opts or {}
	return setmetatable({
		store = store,
		claude_dir = opts.claude_dir,
		fast = opts.fast ~= false,
		manifest = { version = M.VERSION, claude_dir = opts.claude_dir, sessions = {}, slugs = {} },
		dirty_sessions = {}, -- session ids changed here since the last manifest write
		dirty_slugs = {}, -- slugs changed here since the last manifest write
		tried = {}, -- slug -> true: a shard load was tried
		tried_refs = {}, -- session id -> true: a lazy lookup was started
		read_bytes = 0, -- bytes of manifest and shards read (debug)
		read_shards = 0,
	}, M)
end

--- A file name for a slug (slugs are folder names: letters, digits, "-", but
--- anything else is escaped so it can never leave projects/).
function M.shard_name(slug)
	return "projects/" .. slug:gsub("[^%w%-_]", function(c)
		return string.format("%%%02x", c:byte())
	end) .. ".json"
end

local function valid_manifest(self, m)
	return type(m) == "table" and m.version == M.VERSION and m.claude_dir == self.claude_dir and type(m.sessions) == "table" and type(m.slugs) == "table"
end

local function sorted_keys(set)
	local out = {}
	for k in pairs(set) do
		out[#out + 1] = k
	end
	table.sort(out)
	return out
end

--- Reads manifest.json; an unreadable or other-version one counts as none.
--- Returns whether there is one.
function M:load_manifest()
	local m, text = self.store:read(M.MANIFEST)
	self.read_bytes = self.read_bytes + (text and #text or 0)
	if valid_manifest(self, m) then
		self.manifest = m
		return true
	end
	return false
end

--- Migration of the old single file index-cache.json (version 2): when there
--- is no manifest, the old file is split once into shards plus a manifest
--- (so cross-repo parents still resolve at once), then deleted. An unusable
--- old file is just deleted (everything is rebuilt by scanning). repo_of(cwd)
--- -> repo key or nil (the saved repos.json map). Returns "split", "dropped"
--- or nil (nothing to do).
function M:migrate(repo_of)
	if self.store:read(M.MANIFEST) ~= nil then
		return nil
	end
	if sys.read_file(self.store:path(M.LEGACY)) == nil then
		return nil
	end
	local old = self.store:read(M.LEGACY) -- nil when it does not parse
	local result = "dropped"
	if type(old) == "table" and old.version == 2 and old.claude_dir == self.claude_dir and type(old.files) == "table" then
		local shards = {}
		for path, e in pairs(old.files) do
			local slug = index.slug_of(path)
			if slug and type(e) == "table" and type(e.s) == "table" then
				local sh = shards[slug]
				if not sh then
					sh = { version = M.VERSION, claude_dir = self.claude_dir, slug = slug, files = {}, agents = {} }
					shards[slug] = sh
				end
				sh.files[path] = e
				local id = path:match("([^/]+)%.jsonl$")
				if id then
					self.manifest.sessions[id] = slug
				end
			end
		end
		self.store:ensure("projects")
		for slug, sh in pairs(shards) do
			local repos = {}
			for _, e in pairs(sh.files) do
				for cwd in pairs(type(e.s.cwds) == "table" and e.s.cwds or {}) do
					local key = repo_of and repo_of(cwd)
					if key then
						repos[key] = true
					end
				end
			end
			self.manifest.slugs[slug] = { repos = sorted_keys(repos) }
			self.store:write(M.shard_name(slug), sh, { fast = self.fast })
		end
		self.store:write(M.MANIFEST, self.manifest, { fast = self.fast })
		result = "split"
	end
	self.store:remove(M.LEGACY)
	return result
end

--- Known slugs (names), sorted.
function M:slug_names()
	return sorted_keys(self.manifest.slugs)
end

--- repos of a slug from the manifest (array of repo keys).
function M:slug_repos(slug)
	local e = self.manifest.slugs[slug]
	return e and type(e.repos) == "table" and e.repos or {}
end

function M:slug_of_session(id)
	local slug = self.manifest.sessions[id]
	return type(slug) == "string" and slug or nil
end

--- Loads the shard of a slug into idx (once per slug). Returns true when a
--- shard was found and taken.
function M:load_shard(idx, slug)
	if self.tried[slug] then
		return idx.loaded[slug] == true
	end
	self.tried[slug] = true
	local data, text = self.store:read(M.shard_name(slug))
	if data == nil then
		return false
	end
	self.read_bytes = self.read_bytes + #text
	self.read_shards = self.read_shards + 1
	return idx:load(data, slug)
end

--- Sessions referenced (fork parent, continued-in) by `sessions` (id ->
--- summary, as idx:export gives) that are not in it. Returns a list of
--- { id, slug } with a slug known from the manifest, each id once, and
--- never asked for before.
function M:wanted(sessions)
	local out, seen = {}, {}
	for _, s in pairs(sessions) do
		for _, id in ipairs({ s.fork_parent or false, s.continued_in or false }) do
			if id and not sessions[id] and not seen[id] and not self.tried_refs[id] then
				seen[id] = true
				local slug = self:slug_of_session(id)
				if slug then
					out[#out + 1] = { id = id, slug = slug }
				end
			end
		end
	end
	table.sort(out, function(a, b)
		return a.id < b.id
	end)
	return out
end

--- Registers sessions of folders that were listed but not indexed (discovery):
--- ids (from file names) -> slug. Marks the manifest dirty.
function M:note_sessions(slug, ids)
	self.manifest.slugs[slug] = self.manifest.slugs[slug] or { repos = {} }
	self.dirty_slugs[slug] = true
	for _, id in ipairs(ids) do
		if self.manifest.sessions[id] ~= slug then
			self.manifest.sessions[id] = slug
			self.dirty_sessions[id] = true
		end
	end
end

--- Brings the manifest in line with the loaded index: session -> slug, and
--- the repos (from the cwds, repo_of(cwd) -> key or nil) of each slug, added
--- to the known ones. Marks what changed.
function M:refresh(idx, repo_of)
	local repos = {}
	for path, e in pairs(idx.files) do
		local slug = index.slug_of(path)
		local id = path:match("([^/]+)%.jsonl$")
		if slug and id then
			if self.manifest.sessions[id] ~= slug then
				self.manifest.sessions[id] = slug
				self.dirty_sessions[id] = true
			end
			local set = repos[slug]
			if not set then
				set = {}
				repos[slug] = set
			end
			for cwd in pairs(e.s.cwds or {}) do
				local key = repo_of(cwd)
				if key then
					set[key] = true
				end
			end
		end
	end
	for slug, set in pairs(repos) do
		local entry = self.manifest.slugs[slug]
		if not entry then
			entry = { repos = {} }
			self.manifest.slugs[slug] = entry
			self.dirty_slugs[slug] = true
		end
		local have = {}
		for _, k in ipairs(type(entry.repos) == "table" and entry.repos or {}) do
			have[k] = true
		end
		local added = false
		for k in pairs(set) do
			if not have[k] then
				have[k] = true
				added = true
			end
		end
		if added then
			entry.repos = sorted_keys(have)
			self.dirty_slugs[slug] = true
		end
	end
end

--- Merge with the manifest on disk: what is there, plus this process's own
--- changes (they win per key). repos of a slug are united.
function M:merge(disk)
	local m = { version = M.VERSION, claude_dir = self.claude_dir, sessions = {}, slugs = {} }
	if valid_manifest(self, disk) then
		for id, slug in pairs(disk.sessions) do
			m.sessions[id] = slug
		end
		for slug, e in pairs(disk.slugs) do
			m.slugs[slug] = e
		end
	end
	for id in pairs(self.dirty_sessions) do
		m.sessions[id] = self.manifest.sessions[id]
	end
	for slug in pairs(self.dirty_slugs) do
		local mine = self.manifest.slugs[slug]
		if mine then
			local have = {}
			for _, k in ipairs(type(mine.repos) == "table" and mine.repos or {}) do
				have[k] = true
			end
			local theirs = m.slugs[slug]
			for _, k in ipairs(theirs and type(theirs.repos) == "table" and theirs.repos or {}) do
				have[k] = true
			end
			m.slugs[slug] = { repos = sorted_keys(have) }
		end
	end
	return m
end

--- The writes a save needs, as a list of { name, fn }: one per changed shard,
--- then the manifest when it changed. Each fn does one atomic file write and
--- returns the bytes written; run them in small slices.
function M:plan_save(idx, repo_of)
	local items = {}
	self.store:ensure("projects")
	for _, slug in ipairs(idx:dirty_slugs()) do
		items[#items + 1] = {
			name = "shard",
			fn = function()
				local data = idx:dump(slug)
				local bytes
				if next(data.files) == nil and next(data.agents) == nil then
					self.store:remove(M.shard_name(slug))
					bytes = 0
				else
					local ok, n = self.store:write(M.shard_name(slug), data, { fast = self.fast })
					if not ok then
						return 0
					end
					bytes = n or 0
				end
				idx:clear_dirty(slug)
				return bytes
			end,
		}
	end
	items[#items + 1] = {
		name = "manifest",
		fn = function()
			self:refresh(idx, repo_of)
			if next(self.dirty_sessions) == nil and next(self.dirty_slugs) == nil then
				return 0
			end
			local merged = self:merge(self.store:read(M.MANIFEST))
			local ok, n = self.store:write(M.MANIFEST, merged, { fast = self.fast })
			if not ok then
				return 0
			end
			self.manifest = merged
			self.dirty_sessions, self.dirty_slugs = {}, {}
			return n or 0
		end,
	}
	return items
end

return M
