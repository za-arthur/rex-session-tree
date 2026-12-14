-- Fold state that survives popups: state/rex-session-tree/folds.json,
--   { [repoKey] = { [nodeKey] = true (folded) | false (open) } }
-- holding only deviations from the defaults (subagents "a:" and earlier "e:"
-- rows folded, everything else open). Node keys are the row keys of
-- lib/render.lua, stable across rebuilds: "g:<branch>" (branch group),
-- "n:<session id>", "a:<id>" (subagents), "e:<id>" (earlier chain),
-- "x:<id>:<agent id>", "s:<id>:<earlier id>", "b:<id>:<edit uuid>".
-- A process works on live tables (M:get) that nav.lua mutates; save() writes
-- only the repos this process changed, merged into the file as it is on disk
-- right before writing, so popups in different repos do not clobber each other.
-- No rex.* here; the store (lib/state.lua) does the file access.
local dir = debug.getinfo(1, "S").source:match("^@?(.*/)") or "./"
local render = dofile(dir .. "render.lua")

local M = {}
M.__index = M

M.FILE = "folds.json"
M.MAX_PER_REPO = 400
M.MAX_TOTAL = 2000

--- The fold state of a row key that has no entry (see lib/render.lua).
function M.default_folded(key)
	local p = tostring(key):sub(1, 2)
	return p == "a:" or p == "e:"
end

--- The set of every node key of a tree (folds ignored), for pruning.
function M.live_keys(tree)
	local set = {}
	for _, r in ipairs(render.rows(tree, { expand = true })) do
		if r.key then
			set[r.key] = true
		end
	end
	return set
end

--- A copy of a fold table without entries equal to the default, limited to
--- `live` (a set of keys) when given, and to the first MAX_PER_REPO keys.
local function normalized(t, live)
	local keys = {}
	for k, v in pairs(t) do
		if type(v) == "boolean" and v ~= M.default_folded(k) and (not live or live[k]) then
			keys[#keys + 1] = k
		end
	end
	table.sort(keys)
	local out = {}
	for i = 1, math.min(#keys, M.MAX_PER_REPO) do
		out[keys[i]] = t[keys[i]]
	end
	return out
end
M.normalized = normalized

local function sig(t)
	local keys = {}
	for k, v in pairs(t) do
		keys[#keys + 1] = k .. (v and "=1" or "=0")
	end
	table.sort(keys)
	return table.concat(keys, "|")
end

local function valid(data)
	local out = {}
	if type(data) ~= "table" then
		return out
	end
	for repo, t in pairs(data) do
		if type(repo) == "string" and type(t) == "table" then
			local c = {}
			for k, v in pairs(t) do
				if type(k) == "string" and type(v) == "boolean" then
					c[k] = v
				end
			end
			out[repo] = c
		end
	end
	return out
end

function M.new(store)
	return setmetatable({ store = store, disk = {}, mine = {}, base = {} }, M)
end

--- Reads folds.json (a missing or invalid file counts as empty).
function M:load()
	self.disk = valid((self.store:read(M.FILE)))
end

--- The live fold table of a repo (key -> bool), a copy of what was loaded.
function M:get(repo)
	if not self.mine[repo] then
		local t = {}
		for k, v in pairs(self.disk[repo] or {}) do
			t[k] = v
		end
		self.mine[repo] = t
		self.base[repo] = sig(normalized(t))
	end
	return self.mine[repo]
end

--- True when some repo's folds differ from what was loaded or last saved.
function M:dirty()
	for repo, t in pairs(self.mine) do
		if sig(normalized(t)) ~= self.base[repo] then
			return true
		end
	end
	return false
end

--- Writes the repos changed here. live: repo key -> set of the node keys that
--- exist now (from M.live_keys); give it only for a complete tree, entries of
--- nodes not in it are dropped. Returns bytes written (0 when nothing changed).
function M:save(live)
	live = live or {}
	local changed = {}
	for repo, t in pairs(self.mine) do
		local n = normalized(t, live[repo])
		if sig(n) ~= self.base[repo] then
			changed[repo] = n
		end
		-- keep the live table in step (prunes, drops defaults)
		for k in pairs(t) do
			t[k] = nil
		end
		for k, v in pairs(n) do
			t[k] = v
		end
	end
	if next(changed) == nil then
		return 0
	end
	local merged = valid((self.store:read(M.FILE)))
	for repo, n in pairs(changed) do
		merged[repo] = next(n) and n or nil
	end
	-- total cap: drop whole repos other than the ones written here, by name
	local function total()
		local c = 0
		for _, t in pairs(merged) do
			for _ in pairs(t) do
				c = c + 1
			end
		end
		return c
	end
	if total() > M.MAX_TOTAL then
		local names = {}
		for repo in pairs(merged) do
			if not changed[repo] then
				names[#names + 1] = repo
			end
		end
		table.sort(names)
		for _, repo in ipairs(names) do
			if total() <= M.MAX_TOTAL then
				break
			end
			merged[repo] = nil
		end
	end
	local ok, n = self.store:write(M.FILE, merged, { fast = true })
	if not ok then
		return 0
	end
	self.disk = merged
	for repo, t in pairs(self.mine) do
		self.base[repo] = sig(normalized(t))
	end
	return n or 0
end

return M
