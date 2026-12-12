-- PURE (no rex.*, no I/O): session summaries + repo key -> tree.
--   repo -> gitBranch of the latest message -> roots by last activity -> forks
-- A session belongs to every repo any of its cwds maps to.
local M = {}

local function nonempty(s)
	if type(s) == "string" and s ~= "" then
		return s
	end
end

function M.id8(id)
	return tostring(id or ""):sub(1, 8)
end

--- custom title > ai title > last prompt > first prompt > id.
function M.title(s)
	return nonempty(s.custom) or nonempty(s.ai) or nonempty(s.last_prompt) or nonempty(s.first) or M.id8(s.id)
end

--- PR seam: decoration for a branch group (e.g. a PR number). None yet.
function M.decorate_group(branch)
	return nil
end

local function newer(a, b)
	-- Latest activity first; ties broken by id so output is deterministic.
	if (a.activity or "") ~= (b.activity or "") then
		return (a.activity or "") > (b.activity or "")
	end
	return a.id < b.id
end

--- sessions: id -> summary (lib/index.lua export). repo_of: cwd -> repo key.
--- opts.decorate_group overrides the seam.
function M.build(sessions, repo_of, repo_key, opts)
	opts = opts or {}
	local decorate = opts.decorate_group or M.decorate_group

	local nodes = {}
	for id, s in pairs(sessions) do
		local ts, branch
		for cwd, c in pairs(s.cwds or {}) do
			if repo_of(cwd) == repo_key and (not ts or c[1] > ts) then
				ts, branch = c[1], c[2]
			end
		end
		if ts then
			nodes[id] = {
				id = id,
				title = M.title(s),
				ts = s.last_ts or "",
				branch = branch or "",
				cwd = s.last_cwd,
				fork_point = s.fork_point,
				children = {},
			}
		end
	end

	-- Parent links; a parent outside the repo or missing becomes a ghost row.
	local parent = {}
	for id, n in pairs(nodes) do
		local pid = sessions[id].fork_parent
		if pid and pid ~= id and nodes[pid] then
			parent[id] = pid
		elseif pid then
			local known = sessions[pid] ~= nil
			n.ghost = { from = pid, reason = (pid == id) and "cycle" or (known and "other repo" or "missing") }
		end
	end

	-- Break cycles with a visited set: the smallest id of a cycle becomes a root.
	local state = {}
	local ids = {}
	for id in pairs(nodes) do
		ids[#ids + 1] = id
	end
	table.sort(ids)
	for _, start in ipairs(ids) do
		local path, cur = {}, start
		while cur and not state[cur] do
			state[cur] = 1
			path[#path + 1] = cur
			cur = parent[cur]
		end
		if cur and state[cur] == 1 then
			local from
			for i, id in ipairs(path) do
				if id == cur then
					from = i
					break
				end
			end
			local smallest = path[from]
			for i = from, #path do
				if path[i] < smallest then
					smallest = path[i]
				end
			end
			nodes[smallest].ghost = { from = parent[smallest], reason = "cycle" }
			parent[smallest] = nil
		end
		for _, id in ipairs(path) do
			state[id] = 2
		end
	end

	local roots = {}
	for _, id in ipairs(ids) do
		local n = nodes[id]
		if parent[id] then
			local p = nodes[parent[id]]
			p.children[#p.children + 1] = n
		else
			roots[#roots + 1] = n
		end
	end

	local function settle(n)
		n.activity = n.ts
		for _, c in ipairs(n.children) do
			settle(c)
			if (c.activity or "") > n.activity then
				n.activity = c.activity
			end
		end
		table.sort(n.children, newer)
	end
	for _, r in ipairs(roots) do
		settle(r)
	end

	local by_branch, groups = {}, {}
	for _, r in ipairs(roots) do
		local g = by_branch[r.branch]
		if not g then
			g = { branch = r.branch, name = r.branch ~= "" and r.branch or "(no branch)", roots = {}, activity = "" }
			by_branch[r.branch] = g
			groups[#groups + 1] = g
		end
		g.roots[#g.roots + 1] = r
		if r.activity > g.activity then
			g.activity = r.activity
		end
	end
	for _, g in ipairs(groups) do
		table.sort(g.roots, newer)
		g.decoration = g.branch ~= "" and decorate(g.branch) or nil
	end
	table.sort(groups, function(a, b)
		if a.activity ~= b.activity then
			return a.activity > b.activity
		end
		return a.name < b.name
	end)

	local count = 0
	for _ in pairs(nodes) do
		count = count + 1
	end
	return { repo = repo_key, groups = groups, count = count }
end

--- Flat, JSON-friendly copy of a tree (for `cli.lua json=1`).
function M.to_data(tree)
	local function node(n)
		local out = {
			id = n.id,
			title = n.title,
			branch = n.branch,
			last_ts = n.ts,
			cwd = n.cwd,
			ghost = n.ghost and { from = n.ghost.from, reason = n.ghost.reason } or nil,
			children = {},
		}
		for i, c in ipairs(n.children) do
			out.children[i] = node(c)
		end
		return out
	end
	local out = { repo = tree.repo, count = tree.count, groups = {} }
	for i, g in ipairs(tree.groups) do
		local gg = { name = g.name, branch = g.branch, decoration = g.decoration, roots = {} }
		for j, r in ipairs(g.roots) do
			gg.roots[j] = node(r)
		end
		out.groups[i] = gg
	end
	return out
end

return M
