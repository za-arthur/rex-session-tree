-- Run with: luajit tests/run.lua   (UPDATE=1 rewrites the golden files)
local root = debug.getinfo(1, "S").source:match("^@?(.*)/tests/run%.lua$") or "."
if root == "" then root = "." end
if root:sub(1, 1) ~= "/" then
	local p = io.popen("cd " .. root .. " && pwd")
	root = p:read("*l")
	p:close()
end
REX_ST_HEADLESS = true
local sys = dofile(root .. "/lib/sys.lua")
local json = dofile(root .. "/lib/json.lua")
local index = dofile(root .. "/lib/index.lua")
local state = dofile(root .. "/lib/state.lua")
local cache_mod = dofile(root .. "/lib/cache.lua")
local tree = dofile(root .. "/lib/tree.lua")
local render = dofile(root .. "/lib/render.lua")
local live = dofile(root .. "/lib/live.lua")
local repo = dofile(root .. "/lib/repo.lua")
local switch = dofile(root .. "/lib/switch.lua")
local guard = dofile(root .. "/lib/guard.lua")
local reconcile = dofile(root .. "/lib/reconcile.lua")
local nav = dofile(root .. "/lib/nav.lua")
local info = dofile(root .. "/lib/info.lua")
local dash = dofile(root .. "/lib/dash.lua")
local tui = dofile(root .. "/lib/tui.lua")
local mouse = dofile(root .. "/lib/mouse.lua")
local folds_mod = dofile(root .. "/lib/folds.lua")
local linebuf = dofile(root .. "/lib/linebuf.lua")
local sched = dofile(root .. "/lib/sched.lua")
local jobs_mod = dofile(root .. "/lib/jobs.lua")
local livemap = dofile(root .. "/lib/livemap.lua")
local livefeed = dofile(root .. "/lib/livefeed.lua")

local luajit = (arg and arg[-1]) or "luajit"
local update = os.getenv("UPDATE") == "1"
local passed, failed = 0, 0

local function ok(name, cond, detail)
	if cond then
		passed = passed + 1
		print("ok   " .. name)
	else
		failed = failed + 1
		print("FAIL " .. name .. (detail and ("\n" .. detail) or ""))
	end
end

local function sh(cmd)
	local p = io.popen(cmd .. " 2>&1")
	local out = p:read("*a")
	p:close()
	return out
end

local function cli(case, repo_path, extra)
	return sh(string.format("%s %s/cli.lua repo=%s --claude-dir %s/tests/fixtures/%s --no-git ids=1 snippets=1 %s",
		luajit, root, repo_path, root, case, extra or ""))
end

local function golden(name, actual)
	local path = root .. "/tests/golden/" .. name .. ".txt"
	if update then
		local f = assert(io.open(path, "wb"))
		f:write(actual)
		f:close()
	end
	local want = sys.read_file(path)
	ok("golden " .. name, want == actual, "--- want\n" .. tostring(want) .. "--- got\n" .. actual)
end

-- Golden trees -------------------------------------------------------------
for _, case in ipairs({ "linear", "fork", "missing_parent", "cycle", "orphaned", "unknown_types", "truncated", "multi" }) do
	golden(case, cli(case, "/fx/repoA"))
end
golden("multi_repoB", cli("multi", "/fx/repoB"))
golden("fork_json", cli("fork", "/fx/repoA", "json=1"))

-- M2 goldens: chains, rewind branches, fan-out, subagents (default folds, all
-- open, and 32 columns wide)
for _, case in ipairs({ "chain", "edit", "fanout", "subagents" }) do
	golden(case, cli(case, "/fx/repoA"))
	golden(case .. "_open", cli(case, "/fx/repoA", "expand=1"))
	golden(case .. "_w32", cli(case, "/fx/repoA", "expand=1 width=32"))
end
golden("edit_filter", cli("edit", "/fx/repoA", "filter=EXPONENTIAL"))
golden("chain_json", cli("chain", "/fx/repoA", "json=1"))
golden("subagents_json", cli("subagents", "/fx/repoA", "json=1"))

-- Content assertions on top of the goldens ----------------------------------
do
	local out = cli("orphaned", "/fx/repoA")
	ok("orphaned file is skipped", not out:find("SHOULD NOT APPEAR", 1, true))
	out = cli("missing_parent", "/fx/repoA")
	ok("missing parent gives ghost row", out:find("⑂ from 11111111 (missing)", 1, true) ~= nil)
	out = cli("cycle", "/fx/repoA")
	ok("cycle terminates and every session shows once", select(2, out:gsub("%[%d+%]", "")) == 4)
	out = cli("linear", "/fx/repoA")
	ok("custom title beats ai title", out:find("Build fix", 1, true) ~= nil and not out:find("AI title", 1, true))
	ok("branch of the latest message", out:find("feature/x", 1, true) ~= nil and not out:find("▾ main", 1, true))
	out = cli("truncated", "/fx/repoA")
	ok("truncated last line is ignored", out:find("Before truncation", 1, true) ~= nil)
end

-- decorate_group seam --------------------------------------------------------
ok("decorate_group returns nil", tree.decorate_group("main") == nil)

-- Incremental == full -------------------------------------------------------
--- Summaries as JSON, minus mtime (copies of fixtures get new mtimes).
local function stable(idx)
	local e = idx:export()
	for _, s in pairs(e) do
		s.mtime = nil
	end
	return json.encode(e)
end

local function export_of(claude_dir)
	local idx = index.new({ claude_dir = claude_dir })
	idx:scan()
	return stable(idx)
end

local function mktmp()
	local d = sh("mktemp -d /tmp/rst-test.XXXXXX"):gsub("%s+$", "")
	return d
end

local function write(path, data)
	local f = assert(io.open(path, "wb"))
	f:write(data)
	f:close()
end

local function append(path, data)
	local f = assert(io.open(path, "ab"))
	f:write(data)
	f:close()
end

for _, case in ipairs({ "linear", "fork", "cycle", "unknown_types", "truncated", "multi", "chain", "edit", "fanout" }) do
	local src = root .. "/tests/fixtures/" .. case
	local files = sh("cd " .. src .. " && find projects -name '*.jsonl' -not -name '*.orphaned-*'"):gmatch("[^\n]+")
	local tmp = mktmp()
	local full = {}
	for rel in files do
		full[rel] = sys.read_file(src .. "/" .. rel)
		sh("mkdir -p " .. tmp .. "/" .. rel:match("^(.*)/[^/]+$"))
	end
	-- grow every file in three uneven steps that cut through lines
	local idx = index.new({ claude_dir = tmp })
	for step = 1, 3 do
		for rel, data in pairs(full) do
			local upto = step == 3 and #data or math.floor(#data * step * 0.37)
			write(tmp .. "/" .. rel, data:sub(1, upto))
		end
		idx:scan()
	end
	ok("incremental equals full: " .. case, stable(idx) == export_of(src))
	sh("rm -rf " .. tmp)
end

-- Append exactly one more line to a live file: still equal to a fresh scan.
do
	local tmp = mktmp()
	sh("mkdir -p " .. tmp .. "/projects/-p && cp " .. root .. "/tests/fixtures/linear/projects/-fx-repoA/*.jsonl " .. tmp .. "/projects/-p/")
	local idx = index.new({ claude_dir = tmp })
	idx:scan()
	local f = sh("ls " .. tmp .. "/projects/-p/*.jsonl"):gsub("%s+$", "")
	append(f, '{"type":"ai-title","aiTitle":"Appended later"}\n{"type":"custom-title","custom')
	idx:scan()
	local a = idx:export()
	ok("append: title picks up new line, half line waits", a["11111111-1111-4111-8111-111111111111"].ai == "Appended later")
	append(f, 'Title":"Completed"}\n')
	idx:scan()
	ok("append: completed line is read", idx:export()["11111111-1111-4111-8111-111111111111"].custom == "Completed")
	ok("append: equals full", stable(idx) == export_of(tmp))
	-- Shrinking file: rewritten shorter than what was read.
	write(f, '{"type":"user","uuid":"z","timestamp":"2026-02-02T00:00:00.000Z","cwd":"/fx/repoA","gitBranch":"main","isPrompt":true,"message":{"role":"user","content":"x"}}\n')
	idx:scan()
	local s = idx:export()["11111111-1111-4111-8111-111111111111"]
	ok("shrunk file is reparsed from 0", s.custom == nil and s.ai == nil and s.last_ts == "2026-02-02T00:00:00.000Z")
	ok("shrunk: equals full", stable(idx) == export_of(tmp))
	-- Removed file disappears.
	os.remove(f)
	idx:scan()
	ok("removed file leaves the index", next(idx:export()) == nil)
	sh("rm -rf " .. tmp)
end

-- Budgeted scan converges to the same result --------------------------------
do
	local src = root .. "/tests/fixtures/multi"
	local idx = index.new({ claude_dir = src })
	local rounds = 0
	repeat
		idx:scan(1)
		rounds = rounds + 1
	until not idx.pending or rounds > 20
	ok("budgeted scan converges", stable(idx) == export_of(src))
end

-- Tree / render units -------------------------------------------------------
do
	local sessions = {
		a = { id = "a", custom = "A", last_ts = "2026-01-02T00:00:00Z", cwds = { ["/r"] = { "2026-01-02T00:00:00Z", "main" } }, fork_parent = "b" },
		b = { id = "b", custom = "B", last_ts = "2026-01-01T00:00:00Z", cwds = { ["/r"] = { "2026-01-01T00:00:00Z", "main" } }, fork_parent = "a" },
		c = { id = "c", ai = "C", last_ts = "2026-01-03T00:00:00Z", cwds = { ["/other"] = { "2026-01-03T00:00:00Z", "main" } }, fork_parent = "a" },
	}
	local t = tree.build(sessions, function(c) return c == "/r" and "R" or "O" end, "R")
	ok("tree: 2-cycle breaks, c is another repo", t.count == 2 and #t.groups == 1 and #t.groups[1].roots == 1)
	local t2 = tree.build(sessions, function(c) return c == "/r" and "R" or "O" end, "O")
	ok("tree: parent in another repo -> ghost 'other repo'", t2.groups[1].roots[1].ghost.reason == "other repo")
	local rows = render.rows(t, {})
	local n_sessions = 0
	for _, r in ipairs(rows) do
		n_sessions = n_sessions + (r.kind == "session" and 1 or 0)
	end
	ok("render: group + 2 sessions + ghost for the cut cycle", n_sessions == 2 and rows[1].kind == "group" and #rows == 4)
	rows = render.rows(t, { folds = { ["g:main"] = true } })
	ok("render: folded group hides children", #rows == 1)
	rows = render.rows(t, { live = { a = { state = "busy" }, b = { state = "ro" } } })
	local lines = render.lines(rows, { width = 30 })
	local joined = table.concat(lines, "\n")
	ok("render: glyphs", joined:find("●", 1, true) and joined:find("◌", 1, true) and joined:find("RO", 1, true))
	local narrow = render.lines(rows, { width = 10 })
	local fits = true
	for _, l in ipairs(narrow) do
		fits = fits and render.width(l) <= 10
	end
	ok("render: lines never exceed width", fits)
end


-- M2 content assertions ------------------------------------------------------
do
	local out = cli("chain", "/fx/repoA", "expand=1")
	ok("chain: A->B->C is one row headed by the newest, marked (3)", out:find("↪ (3) Migration part three [33333333]", 1, true) ~= nil
		and not out:find("^.-%[11111111%]%s*\n.-%[11111111%]") and select(2, out:gsub("%[33333333%]", "")) == 1)
	ok("chain: older segments sit under 'earlier (2)', newest first",
		out:find("↪ earlier (2)", 1, true) ~= nil and out:find("%[22222222%].-%[11111111%]") ~= nil)
	ok("chain: broken chain (target file missing) is its own head, marked (1?)", out:find("↪ (1?) Broken chain [44444444]", 1, true) ~= nil)
	local d = cli("chain", "/fx/repoA")
	ok("chain: 'earlier' is collapsed by default", d:find("▸  ↪ earlier (2)", 1, true) ~= nil and not d:find("[22222222]", 1, true))
	ok("chain: count is logical rows", d:find("repoA (2)", 1, true) == 1)
	out = cli("edit", "/fx/repoA")
	ok("edit: abandoned prompt is a rewind child with time and snippet",
		out:find('↺ edit 14:02 "Use exponential backoff with jitter', 1, true) ~= nil)
	ok("edit: the active branch is not listed", select(2, out:gsub("↺", "")) == 1)
	ok("edit: no snippet without snippets=1", not cli("edit", "/fx/repoA", "snippets=0"):find("exponential", 1, true))
	out = cli("fanout", "/fx/repoA", "expand=1")
	ok("fan-out: parallel tool_results do not produce a rewind row", not out:find("↺", 1, true))
	out = cli("subagents", "/fx/repoA")
	ok("subagents: group collapsed by default", out:find("▸  » 2 subagents", 1, true) ~= nil and not out:find("Explore:", 1, true))
	out = cli("subagents", "/fx/repoA", "expand=1")
	ok("subagents: children show type and description", out:find("» Explore: Find the index code", 1, true) ~= nil
		and out:find("◦ » general-purpose: Run the long benchmark suite", 1, true) ~= nil)
	ok("subagents: sidechain transcripts are not sessions", not out:find("SHOULD NOT APPEAR", 1, true) and out:find("repoA (1)", 1, true) == 1)
end

-- Branch points: tool_result fan-out is not one; cache round trip rebuilds the graph
do
	local function export_case(case)
		local idx = index.new({ claude_dir = root .. "/tests/fixtures/" .. case })
		idx:scan()
		return idx
	end
	local e = export_case("edit"):export()["55555555-5555-4555-8555-555555555555"]
	ok("index: edit fixture has one abandoned branch", e.branches and #e.branches == 1 and e.branches[1].uuid == "u2" and e.branches[1].parent == "a1")
	ok("index: fan-out fixture has no branches", next((function()
		local t = {}
		for _, s in pairs(export_case("fanout"):export()) do
			t[#t + 1] = s.branches
		end
		return t
	end)()) == nil)
	ok("index: first_ts and message count", e.first_ts == "2026-02-01T13:00:00.000Z" and e.n == 7)
	-- restart from the persisted cache, then the file grows: same as a fresh scan
	local tmp = mktmp()
	sh("mkdir -p " .. tmp .. "/projects/-p && cp " .. root .. "/tests/fixtures/edit/projects/-fx-repoA/*.jsonl " .. tmp .. "/projects/-p/")
	local idx = index.new({ claude_dir = tmp })
	idx:scan()
	local cache = json.decode(json.encode(idx:dump()))
	ok("index: the graph is not persisted", next(cache.files) ~= nil and (function()
		for _, f in pairs(cache.files) do
			if f.par then
				return false
			end
		end
		return true
	end)())
	local idx2 = index.new({ claude_dir = tmp })
	idx2:load(cache)
	local f = sh("ls " .. tmp .. "/projects/-p/*.jsonl"):gsub("%s+$", "")
	append(f, '{"type":"user","uuid":"u5","parentUuid":"u4","timestamp":"2026-02-01T15:00:00.000Z","cwd":"/fx/repoA","gitBranch":"main","message":{"role":"user","content":"More"}}\n')
	append(f, '{"type":"last-prompt","lastPrompt":"More","leafUuid":"u5"}\n')
	idx2:scan()
	local b = idx2:export()["55555555-5555-4555-8555-555555555555"].branches
	ok("index: after restart + growth the branch is still found", b and #b == 1 and b[1].uuid == "u2")
	ok("index: restart + growth equals a fresh scan", stable(idx2) == export_of(tmp))
	-- a second real prompt under a node that is NOT on the leaf path: both kids are in an abandoned branch
	sh("rm -rf " .. tmp)
	-- subagent metas: incremental and changed-only reads
	tmp = mktmp()
	sh("cp -R " .. root .. "/tests/fixtures/subagents/projects " .. tmp .. "/projects")
	local reads = {}
	local idx3 = index.new({ claude_dir = tmp, read_file = function(p)
		reads[#reads + 1] = p
		return sys.read_file(p)
	end })
	idx3:scan()
	local ag = idx3:export()["77777777-7777-4777-8777-777777777777"].agents
	ok("subagents: 2 metas, one unfinished", ag and #ag == 2 and ag[1].finished == true and ag[2].finished == false and ag[1].type == "Explore")
	local n0 = #reads
	idx3:scan()
	ok("subagents: unchanged metas are not read again", #reads == n0 and n0 == 2)
	local mp = tmp .. "/projects/-fx-repoA/77777777-7777-4777-8777-777777777777/subagents/agent-bbb222.meta.json"
	write(mp, '{"agentType":"general-purpose","description":"Run the long benchmark suite","finished":true,"spawnDepth":1}')
	idx3:scan()
	ag = idx3:export()["77777777-7777-4777-8777-777777777777"].agents
	ok("subagents: a changed meta is read again", #reads == n0 + 1 and ag[2].finished == true)
	os.remove(mp)
	idx3:scan()
	ok("subagents: a removed meta leaves the index", #idx3:export()["77777777-7777-4777-8777-777777777777"].agents == 1)
	sh("rm -rf " .. tmp)
end

-- Render / filter / folds / nav units -----------------------------------------
do
	local function build(case)
		local idx = index.new({ claude_dir = root .. "/tests/fixtures/" .. case })
		idx:scan()
		return tree.build(idx:export(), function() return "R" end, "R")
	end
	local function keys(rows)
		local t = {}
		for i, r in ipairs(rows) do
			t[i] = r.key or r.kind
		end
		return t
	end
	local function has(rows, kind)
		for _, r in ipairs(rows) do
			if r.kind == kind then
				return true
			end
		end
		return false
	end
	local t = build("subagents")
	local rows = render.rows(t, {})
	ok("folds: subagent group is collapsed by default", has(rows, "agents") and not has(rows, "agent"))
	local folds = {}
	local sel
	for i, r in ipairs(rows) do
		if r.kind == "agents" then
			sel = i
		end
	end
	ok("folds: toggle unfolds the default-collapsed group", nav.toggle(rows, sel, folds) and folds[rows[sel].key] == false)
	rows = render.rows(t, { folds = folds })
	ok("folds: children appear after unfolding", has(rows, "agent"))
	for i, r in ipairs(rows) do
		if r.kind == "agents" then
			sel = i
		end
	end
	ok("folds: toggle again folds", nav.toggle(rows, sel, folds) and folds[rows[sel].key] == true and not has(render.rows(t, { folds = folds }), "agent"))
	-- h / l / g / G
	folds = {}
	nav.unfold(rows, sel, folds)
	rows = render.rows(t, { folds = { [rows[sel].key] = false } })
	local leaf
	for i, r in ipairs(rows) do
		if r.kind == "agent" then
			leaf = leaf or i
		end
	end
	local up = nav.fold(rows, leaf, {})
	ok("nav: h on a leaf jumps to its parent group", rows[up].kind == "agents")
	local f2 = {}
	local same = nav.fold(rows, up, f2)
	ok("nav: h on an open group folds it", same == up and f2[rows[up].key] == true)
	local up2 = nav.fold(render.rows(t, { folds = f2 }), up, f2)
	ok("nav: h on a folded group jumps to the session", render.rows(t, { folds = f2 })[up2].kind == "session")
	ok("nav: l unfolds a folded row, no-op on an open one",
		nav.unfold(render.rows(t, { folds = f2 }), up, f2) and f2[rows[up].key] == false and not nav.unfold(rows, up, {}))
	ok("nav: g and G", nav.top(rows) == 1 and nav.bottom(rows) == #rows)
	ok("nav: move skips ghosts and stops at the ends", nav.move(rows, 1, -1) == 1 and nav.move(rows, #rows, 1) == #rows and nav.move(rows, 1, 1) == 2)
	ok("nav: edit text", nav.edit("ab", "c") == "abc" and nav.edit("abé", "\127") == "ab" and nav.edit("ab", "\1") == "ab")

	-- filter: matches plus ancestors, case-insensitive, ignores folds
	rows = render.rows(t, { filter = "BENCHMARK" })
	local kinds = {}
	for _, r in ipairs(rows) do
		kinds[#kinds + 1] = r.kind
	end
	ok("filter: match inside a collapsed group shows its ancestors", table.concat(kinds, ",") == "group,session,agents,agent")
	ok("filter: the sibling that does not match is hidden", not table.concat(render.lines(rows, { width = 60 }), "\n"):find("Explore", 1, true))
	rows = render.rows(t, { filter = "agent session" })
	ok("filter: matches the session title only, no children", #rows == 2 and rows[2].kind == "session")
	rows = render.rows(t, { filter = "MAIN" })
	ok("filter: matches the branch name", #rows == 2 and rows[2].kind == "session")
	rows = render.rows(t, { filter = "zzz-nothing" })
	ok("filter: no match -> no rows", #rows == 0)
	local te = build("edit")
	rows = render.rows(te, { filter = "exponential" })
	ok("filter: matches a rewind snippet, keeps its session", #rows == 3 and rows[3].kind == "branch" and rows[2].kind == "session")
	rows = render.rows(te, { filter = "exponential", snippets = false })
	ok("filter: still matches the snippet when it is not displayed", #rows == 3)
	local tc = build("chain")
	rows = render.rows(tc, { filter = "part one" })
	ok("filter: matches an earlier segment through its ancestors", has(rows, "segment") and has(rows, "earlier") and #rows == 4)
	ok("filter: only the filter changes, folds untouched", #render.rows(tc, {}) < #render.rows(tc, { expand = true }))

	-- continued-in cycle and self link terminate; a fork of an older segment nests under the head
	do
		local function sess(id, ts, extra)
			local x = { id = id, custom = id, last_ts = ts, cwds = { ["/r"] = { ts, "main" } } }
			for k, v in pairs(extra or {}) do
				x[k] = v
			end
			return x
		end
		local tt = tree.build({
			a = sess("a", "2026-01-01T00:00:00Z", { continued_in = "b" }),
			b = sess("b", "2026-01-02T00:00:00Z", { continued_in = "a" }),
			s = sess("s", "2026-01-03T00:00:00Z", { continued_in = "s" }),
		}, function() return "R" end, "R")
		local r = render.rows(tt, { expand = true })
		local n_sessions = 0
		for _, x in ipairs(r) do
			n_sessions = n_sessions + ((x.kind == "session" or x.kind == "segment") and 1 or 0)
		end
		ok("chain: continued-in cycle and self link terminate, nothing lost", n_sessions == 3)
		local t3 = tree.build({
			a = sess("a", "2026-01-01T00:00:00Z", { continued_in = "b" }),
			b = sess("b", "2026-01-02T00:00:00Z"),
			f = sess("f", "2026-01-03T00:00:00Z", { fork_parent = "a" }),
		}, function() return "R" end, "R")
		local head = t3.groups[1].roots[1]
		ok("chain: a fork of an older segment nests under the head", #t3.groups[1].roots == 1 and head.id == "b" and #head.children == 1 and head.children[1].id == "f")
	end

	-- width 32
	for _, case in ipairs({ "chain", "edit", "subagents" }) do
		local r = render.rows(build(case), { expand = true, live = {}, now = 1800000000 })
		local fit = true
		for _, l in ipairs(render.lines(r, { width = 32, ids = true })) do
			fit = fit and render.width(l) == 32
		end
		ok("render: width 32 exact for " .. case, fit)
	end
	ok("footer: hint fits 31 columns", render.width(info.footer_hint(31)) <= 31 and info.footer_hint(31):find("?", 1, true) ~= nil)
	ok("footer: filter text shown", info.filter_footer("abc", true, 31):find("/abc", 1, true) == 1 and render.width(info.filter_footer(string.rep("x", 60), false, 31)) <= 31)

	-- info box
	local n = tree.build({
		["abcdef12-0000"] = { id = "abcdef12-0000", custom = "A rather long custom title for the info box test", last_ts = "2026-03-02T09:30:00Z", first_ts = "2026-03-01T08:00:00Z", n = 42,
			first = "first prompt of the session", last_prompt = "last prompt of the session", last_cwd = "/Users/someone/projects/a/very/deep/directory/name",
			cwds = { ["/r"] = { "2026-03-02T09:30:00Z", "feature/some-long-branch-name" } } },
	}, function() return "R" end, "R").groups[1].roots[1]
	for _, w in ipairs({ 28, 32, 40 }) do
		local lines = info.lines(n, { width = w, state = "busy" })
		local fit = true
		for _, l in ipairs(lines) do
			fit = fit and render.width(l) <= w
		end
		ok("info: fits width " .. w, fit)
	end
	local text = table.concat(info.lines(n, { width = 32, state = "busy" }), "\n")
	ok("info: fields", text:find("abcdef12", 1, true) and text:find("2026-03-01 08:00", 1, true) and text:find("2026-03-02 09:30", 1, true)
		and text:find("42", 1, true) and text:find("busy", 1, true) and text:find("feature/some", 1, true) and text:find("first prompt", 1, true)
		and text:find("last prompt", 1, true) and text:find("/Users/someone", 1, true))
	golden("info_w32", text .. "\n")
	ok("info: no selection", info.lines(nil, { width = 30 })[2] == "(no session selected)")
	ok("help: lines fit", (function()
		for _, l in ipairs(info.help_lines(30)) do
			if render.width(l) > 30 then
				return false
			end
		end
		return true
	end)())
	ok("wrap: at most N lines", #info.wrap("use /rewind (Esc Esc) to pick this branch - and more words here", 31, 3) <= 3)

	-- fork command (the split path of switch.lua)
	local c = switch.split_command("/bin/claude", "abc", true)
	ok("fork: claude --resume <id> --fork-session", #c == 4 and c[2] == "--resume" and c[3] == "abc" and c[4] == "--fork-session")
	c = switch.split_command("/bin/claude", "abc", false)
	ok("resume split has no --fork-session", #c == 3)
end

-- Live: pid reuse guard -----------------------------------------------------
do
	local files = {
		["/c/sessions/100.json"] = '{"pid":100,"sessionId":"s-ok","cwd":"/x","status":"busy","procStart":"Thu Dec 10 13:59:18 2026","kind":"interactive"}',
		["/c/sessions/200.json"] = '{"pid":200,"sessionId":"s-reused","cwd":"/x","status":"idle","procStart":"Thu Dec 10 13:59:18 2026","kind":"interactive"}',
		["/c/sessions/300.json"] = '{"pid":300,"sessionId":"s-dead","cwd":"/x","status":"idle","procStart":"Thu Dec 10 13:59:18 2026"}',
	}
	local opened = {}
	local exec = function(argv)
		if argv[1] == "ls" then
			return { ok = true, stdout = "100.json\n100.abcdef.key\n200.json\n300.json\n" }
		end
		return { ok = true, stdout = "  100 Thu Dec 10 13:59:18 2026\n  200 Fri Dec 11 08:00:00 2026\n" }
	end
	local map = live.read({ claude_dir = "/c", exec = exec, read_file = function(p)
		opened[#opened + 1] = p
		return files[p]
	end })
	ok("live: matching procStart is live", map["s-ok"] and map["s-ok"].state == "busy")
	ok("live: reused pid rejected", map["s-reused"] == nil)
	ok("live: dead pid rejected", map["s-dead"] == nil)
	local touched_key = false
	for _, p in ipairs(opened) do
		touched_key = touched_key or p:find("%.key$") ~= nil
	end
	ok("live: *.key files are never read", not touched_key)
	live.attach_blocks(map, { ["block:1"] = { pids = { [100] = true }, session_id = "S", window_id = "W" } })
	ok("live: pid -> block mapping", map["s-ok"].block_id == "block:1" and map["s-ok"].state == "busy")
	local m2 = { x = { pid = 5, state = "idle", status = "idle", kind = "interactive" } }
	live.attach_blocks(m2, {})
	ok("live: no block -> RO", m2.x.state == "ro")
end

-- Switch planning -----------------------------------------------------------
do
	local rp = function(p)
		return (p:gsub("^/tmp/", "/private/tmp/"))
	end
	local sel = { id = "s-new", last_cwd = "/private/tmp/p" }
	local ws = { window_id = "W", last_work_block = "b1" }
	local function claude(block, status, cwd, window)
		return { pid = 1, status = status, cwd = cwd or "/tmp/p", block_id = block, window_id = window or "W", kind = "interactive", state = status }
	end
	local function plan(live, w, s)
		return switch.plan(s or sel, live, w or ws, { realpath = rp })
	end
	local p = plan({ a = claude("b1", "idle") })
	ok("plan: idle + same cwd (realpath) -> inplace", p.action == "inplace" and p.block == "b1" and p.id == "a")
	ok("plan: busy -> split", plan({ a = claude("b1", "busy") }).action == "split")
	ok("plan: waiting -> split", plan({ a = claude("b1", "waiting") }).action == "split")
	ok("plan: other cwd -> split", plan({ a = claude("b1", "idle", "/tmp/q") }).reason == "other project")
	p = plan({ a = claude("b1", "idle"), b = claude("b2", "idle") }, { window_id = "W" })
	ok("plan: several claude panes, no last_work -> split", p.action == "split" and p.reason == "several claude panes")
	p = plan({ a = claude("b1", "idle"), b = claude("b2", "idle") })
	ok("plan: several panes, last_work is one -> inplace there", p.action == "inplace" and p.block == "b1")
	p = plan({ a = claude("b2", "idle") }, { window_id = "W", last_work_block = "shell" })
	ok("plan: last_work not claude, only one claude pane -> inplace", p.action == "inplace" and p.block == "b2")
	p = plan({ a = claude("b2", "idle"), b = claude("b3", "idle") }, { window_id = "W", last_work_block = "shell" })
	ok("plan: last_work not claude, two claude panes -> split", p.action == "split")
	ok("plan: no claude pane -> split", plan({}).action == "split")
	ok("plan: claude in another window ignored", plan({ a = claude("b9", "idle", nil, "W2") }).reason == "no claude pane")
	p = plan({ ["s-new"] = claude("b5", "idle", nil, "W2"), a = claude("b1", "idle") })
	ok("plan: selected live in Rex -> focus", p.action == "focus" and p.block == "b5")
	p = plan({ ["s-new"] = { pid = 9, status = "idle", cwd = "/tmp/p", kind = "interactive", state = "ro" } })
	ok("plan: selected live outside Rex -> refuse", p.action == "refuse")
	ok("plan: bg session is not a target", plan({ a = { pid = 1, status = "idle", cwd = "/tmp/p", block_id = "b1", window_id = "W", kind = "bg" } }).action == "split")
	local live0 = { a = claude("b1", "idle") }
	live0.a.pid = 7
	local pl = plan(live0)
	local screen = function(name)
		return sys.read_file(root .. "/tests/fixtures/screens/" .. name .. ".txt")
	end
	local idle_rec = { { state = "idle", app = "claude-code", effective_app = "claude-code", owner = { pid = 7 } } }
	local good = { records = idle_rec, screen = screen("idle_empty") }
	local function safe(fresh, probe)
		return switch.still_safe(pl, sel, fresh, live0, rp, probe or good)
	end
	local f_idle = { a = { pid = 7, status = "idle", cwd = "/tmp/p" } }
	ok("recheck: unchanged -> safe", safe(f_idle))
	ok("recheck: now busy -> not safe", not safe({ a = { pid = 7, status = "busy", cwd = "/tmp/p" } }))
	ok("recheck: pid reused -> not safe", not safe({ a = { pid = 8, status = "idle", cwd = "/tmp/p" } }))
	ok("recheck: gone -> not safe", not safe({}))
	ok("recheck: selected went live -> not safe", not safe({ a = { pid = 7, status = "idle", cwd = "/tmp/p" }, ["s-new"] = { pid = 3 } }))
	ok("recheck: pane not inspected -> not safe", not switch.still_safe(pl, sel, f_idle, live0, rp, nil))
	ok("recheck: permission screen, file still idle -> not safe", not safe(f_idle, { records = idle_rec, screen = screen("permission") }))
	ok("recheck: blocked rex status, file still idle -> not safe",
		not safe(f_idle, { records = { { state = "blocked", kind = "permission", app = "claude-code", owner = { pid = 7 } } }, screen = screen("idle_empty") }))
	-- guard -----------------------------------------------------------------
	local function g(name, over)
		local t = { pid = 7, status = "idle", records = idle_rec, screen = screen(name) }
		for k, v in pairs(over or {}) do
			t[k] = v
		end
		return guard.at_prompt(t)
	end
	ok("guard: idle empty prompt -> ok", g("idle_empty"))
	ok("guard: idle prompt with a draft -> ok", g("idle_draft"))
	ok("guard: permission prompt screen -> no", not g("permission"))
	ok("guard: trust dialog screen -> no", not g("trust"))
	ok("guard: busy screen -> no", not g("busy"))
	ok("guard: file status waiting -> no", not g("idle_empty", { status = "waiting" }))
	ok("guard: waitingFor set -> no", not g("idle_empty", { waiting_for = "permission prompt" }))
	ok("guard: no rex records -> no", not g("idle_empty", { records = {} }))
	ok("guard: records nil -> no", not g("idle_empty", { records = false }))
	ok("guard: record of another pid only -> no", not g("idle_empty", { pid = 8 }))
	ok("guard: rex status working -> no", not g("idle_empty", { records = { idle_rec[1], { state = "working", app = "claude-code", owner = { pid = 7 } } } }))
	ok("guard: no screen -> no", not g("idle_empty", { screen = false }))
	ok("guard: empty screen -> no", not g("idle_empty", { screen = "" }))
	local box = "\n" .. string.rep("\226\148\128", 20) .. "\n"
	local footer = "  Sonnet\n  manual mode on"
	ok("guard: synthetic plain prompt -> ok", guard.screen_ok("hello" .. box .. "\226\157\175 hi" .. box .. footer))
	ok("guard: option list inside box -> no", not guard.screen_ok("hello" .. box .. "\226\157\175 1. Yes" .. box .. footer))
	ok("guard: dialog text above the box -> no", not guard.screen_ok("Do you want to proceed?" .. box .. "\226\157\175 " .. box .. footer))
	ok("guard: selection hint in footer -> no", not guard.screen_ok("x" .. box .. "\226\157\175 " .. box .. "  Enter to confirm \194\183 Esc to cancel"))
	ok("guard: no input box -> no", not guard.screen_ok("just text\nmore text\n$ "))
	ok("guard: bypass-permissions footer is fine", guard.screen_ok("x" .. box .. "\226\157\175 " .. box .. "  bypass permissions on"))
	ok("guard: bash-mode prompt (!) -> no", not guard.screen_ok("x" .. box .. "! ls" .. box .. footer))
	-- reconcile ---------------------------------------------------
	ok("reconcile: session_created payload shape", reconcile.event_session_id({ session = { session_id = "S1" } }, {}) == "S1")
	ok("reconcile: session_created flat shape", reconcile.event_session_id({ session_id = "S2" }, {}) == "S2")
	ok("reconcile: session_created falls back to ctx", reconcile.event_session_id({}, { session_id = "S3" }) == "S3")
	ok("reconcile: nothing -> nil", reconcile.event_session_id(nil, nil) == nil)
	local un = reconcile.unattached({ { session_id = "A" }, { session_id = "B" }, { session_id = "C" } }, { B = true })
	ok("reconcile: unattached sessions", #un == 2 and un[1] == "A" and un[2] == "C")
	ok("clear keys: ctrl-e, 20x ctrl-k, 20x ctrl-u, no esc", switch._clear_keys():sub(1, 1) == "\5" and #switch._clear_keys() == 41 and not switch._clear_keys():find("\27", 1, true))
end

-- Dashboard (float): pure parts ------------------------------------------------
do
	-- layout by width
	local l69, l70, l100, l200 = dash.layout(69), dash.layout(70), dash.layout(100), dash.layout(200)
	ok("dash layout: 69 columns -> single column", not l69.wide and l69.tree_w == 68 and l69.info_w == 0)
	ok("dash layout: 70 columns -> two columns", l70.wide)
	ok("dash layout: 100 columns split ~60/40", l100.wide and l100.width == 99 and l100.tree_w == 59 and l100.tree_w + l100.sep + l100.info_w == 99)
	ok("dash layout: 200 columns still fills the width", l200.tree_w + l200.sep + l200.info_w == l200.width)
	ok("dash info: column on by default when wide, box off when narrow", dash.info_visible(true, nil) and not dash.info_visible(false, nil))
	ok("dash info: p toggles both", dash.toggle_info(true, nil) == false and dash.toggle_info(false, nil) == true and dash.toggle_info(true, false) == true)

	-- window state from the origin pane plus the live map
	local view = { windows = {
		{ window_id = "W1", layers = { { kind = "tiled", blocks = {
			{ block_id = "B1", creator_name = "com.superlogical.terminal", label = "shell" },
			{ block_id = "B2", creator_name = "com.superlogical.terminal", label = "shell" },
			{ block_id = "X", creator_name = "other", label = "shell" } } },
		  { kind = "float", layer_id = "L1", blocks = { { block_id = "DB", creator_name = "com.superlogical.terminal", label = "Session Tree Dashboard" } } } } },
		{ window_id = "W2", layers = { { kind = "tiled", blocks = { { block_id = "B3", creator_name = "com.superlogical.terminal", label = "shell" } } } } } } }
	local entries = dash.terminal_blocks(view, "S1")
	ok("dash blocks: terminals only, no dashboard", #entries == 3 and entries[1].block_id == "B1" and entries[3].window_id == "W2")
	local procs = { B1 = { foreground = { pid = 11 }, ancestors = { { pid = 10 } } }, B2 = { foreground = { pid = 21 } }, B3 = { foreground = { pid = 31 } } }
	local blocks = dash.blocks_map(entries, procs)
	ok("dash blocks: pids of foreground and ancestors", blocks.B1.pids[11] and blocks.B1.pids[10] and blocks.B2.pids[21] and blocks.B1.window_id == "W1")
	local lv = {
		C1 = { pid = 10, status = "idle", cwd = "/r", state = "idle" },
		C2 = { pid = 99, status = "busy", cwd = "/r", state = "busy" },
	}
	live.attach_blocks(lv, blocks)
	ok("dash live: joined by pid, unmatched is read-only", lv.C1.block_id == "B1" and lv.C1.window_id == "W1" and lv.C2.state == "ro")
	local ws = dash.window_state("B1", blocks, "Wx")
	ok("dash window state: origin is the last work block", ws.window_id == "W1" and ws.last_work_block == "B1")
	ws = dash.window_state("GONE", blocks, "Wx")
	ok("dash window state: unknown origin -> passed window, no anchor", ws.window_id == "Wx" and ws.last_work_block == nil)
	-- the plan works from that state: in place into the idle Claude of the origin pane
	local plan = switch.plan({ id = "OLD", last_cwd = "/r" }, lv, dash.window_state("B1", blocks, "W1"))
	ok("dash plan: idle claude in the origin pane -> inplace", plan.action == "inplace" and plan.block == "B1" and plan.id == "C1")
	plan = switch.plan({ id = "OLD", last_cwd = "/r" }, lv, dash.window_state("B2", blocks, "W1"))
	ok("dash plan: origin pane without claude, one claude in the tab -> still that one", plan.action == "inplace" and plan.block == "B1")
	lv.C1.status = "busy"
	plan = switch.plan({ id = "OLD", last_cwd = "/r" }, lv, dash.window_state("B1", blocks, "W1"))
	ok("dash plan: busy -> split", plan.action == "split" and plan.reason == "busy")
	plan = switch.plan({ id = "C2", last_cwd = "/r" }, lv, dash.window_state("B1", blocks, "W1"))
	ok("dash plan: live outside Rex -> refuse", plan.action == "refuse")

	-- origin, float, size
	ok("dash origin: the focused pane", dash.pick_origin(view.windows[1], "B2") == "B2")
	ok("dash origin: focused dashboard -> first work pane", dash.pick_origin(view.windows[1], "DB") == "B1")
	ok("dash origin: nothing usable -> nil", dash.pick_origin({ layers = { { kind = "tiled", blocks = { { block_id = "DB", creator_name = "com.superlogical.terminal", label = "Session Tree Dashboard" } } } } }, "DB") == nil)
	local fd = dash.find_dashboard(view.windows[1])
	ok("dash find: floating dashboard found by label", fd and fd.layer_id == "L1" and fd.block_id == "DB" and not fd.tiled and dash.find_dashboard(view.windows[2]) == nil)

	-- docking: placement, closing after an action, following the focus, the toggle
	local function docked_window(focused)
		return { window_id = "W9", focused_block_id = focused, layers = { { kind = "tiled", layer_id = "T", blocks = {
			{ block_id = "P1", creator_name = "com.superlogical.terminal", label = "shell" },
			{ block_id = "P2", creator_name = "com.superlogical.terminal", label = "shell" },
			{ block_id = "WEB", creator_name = "com.superlogical.browser", label = "web" },
			{ block_id = "DK", creator_name = "com.superlogical.terminal", label = "Session Tree Dashboard" } } } } }
	end
	local fp = dash.placement(view, "DB")
	ok("dash place: floating layer", fp and not fp.tiled and fp.window_id == "W1" and fp.layer_id == "L1")
	local tp = dash.placement({ windows = { docked_window("P1") } }, "DK")
	ok("dash place: tiled layer, with window and focus", tp and tp.tiled and tp.window_id == "W9" and tp.focused_block_id == "P1")
	ok("dash place: unknown layer kind counts as floating", not dash.placement({ windows = { { window_id = "W", layers = { { kind = "weird", blocks = { { block_id = "Q" } } } } } } }, "Q").tiled)
	ok("dash place: missing block or view -> nil", dash.placement(view, "NOPE") == nil and dash.placement(nil, "DB") == nil and dash.placement(view, nil) == nil)
	ok("dash close: floating closes, tiled and unknown stay", dash.should_close_after_action(fp) and not dash.should_close_after_action(tp) and not dash.should_close_after_action(nil))
	local da = dash.after_action("focused live session", false, "P1", "S1", tp)
	ok("dash after: docked success stays open, focuses the target", not da.close and not da.err and da.focus_block == "P1" and da.focus_session == "S1")
	da = dash.after_action("focused live session", false, "P1", "S1", fp)
	ok("dash after: floating success closes", da.close and da.focus_block == "P1")
	da = dash.after_action("busy", true, nil, nil, fp)
	ok("dash after: error stays open even floating", not da.close and da.err)
	ok("dash follow: docked, another terminal focused -> new origin", dash.follow_origin(tp, "DK", "P2") == "P1")
	ok("dash follow: same as the origin -> nothing", dash.follow_origin(tp, "DK", "P1") == nil)
	ok("dash follow: focus on the dashboard itself -> nothing", dash.follow_origin(dash.placement({ windows = { docked_window("DK") } }, "DK"), "DK", "P1") == nil)
	ok("dash follow: focus on a non-terminal block -> nothing", dash.follow_origin(dash.placement({ windows = { docked_window("WEB") } }, "DK"), "DK", "P1") == nil)
	ok("dash follow: no focused block -> nothing", dash.follow_origin(dash.placement({ windows = { docked_window(nil) } }, "DK"), "DK", "P1") == nil)
	ok("dash follow: floating never follows", dash.follow_origin(fp, "DB", "B1") == nil and dash.follow_origin(nil, "DB", "B1") == nil)
	local fw = view.windows[1]
	fw.focused_block_id = "B2"
	ok("dash toggle: floating dashboard -> close its layer", dash.toggle_plan(fw).action == "close_layer" and dash.toggle_plan(fw).layer_id == "L1")
	ok("dash toggle: no dashboard -> open", dash.toggle_plan(view.windows[2]).action == "open")
	local tw = docked_window("P1")
	local tpl = dash.toggle_plan(tw)
	ok("dash toggle: docked and not focused -> focus it", tpl.action == "focus" and tpl.block_id == "DK")
	tpl = dash.toggle_plan(docked_window("DK"))
	ok("dash toggle: docked and focused -> close the block", tpl.action == "close_block" and tpl.block_id == "DK")
	local both = docked_window("DK")
	both.layers[#both.layers + 1] = { kind = "floating", layer_id = "F", blocks = { { block_id = "DF", creator_name = "com.superlogical.terminal", label = "Session Tree Dashboard" } } }
	ok("dash toggle: a float wins over a docked one", dash.toggle_plan(both).action == "close_layer" and dash.toggle_plan(both).layer_id == "F")
	local layout = { rect = { 0, 0, 1, 1 }, split = { before = { rect = { 0, 0, 0.5, 1 }, block_id = "B1" }, after = { rect = { 0.5, 0, 0.5, 1 }, block_id = "B2" } } }
	local rect = dash.find_rect(layout, "B2")
	ok("dash rect: found in a split", rect and rect[1] == 0.5 and dash.find_rect(layout, "nope") == nil)
	local wc, wr = dash.window_cells({ columns = 100, rows = 50 }, rect)
	ok("dash window cells from a half-width pane", wc == 200 and wr == 50)
	local b = dash.bounds(200, 60, 100, 30)
	ok("dash bounds: 100x30 centred in 200x60", b[1] == 0.25 and b[2] == 0.25 and b[3] == 0.5 and b[4] == 0.5)
	b = dash.bounds(80, 24, 100, 30)
	ok("dash bounds: clamped to a small window, inside it", b[3] < 1 and b[4] < 1 and b[1] + b[3] <= 1 and b[2] + b[4] <= 1 and b[3] >= 0.95 - 0.03)
	b = dash.bounds(101, 31, 100, 30)
	ok("dash bounds: never past the edge", b[1] >= 0 and b[1] + b[3] <= 1 and b[2] + b[4] <= 1)

	-- after an action
	local d = dash.after_action("resumed in pane", false, "B1", "S1", fp)
	ok("dash after: success closes and focuses the target", d.close and d.focus_block == "B1" and d.focus_session == "S1")
	d = dash.after_action("live outside Rex (pid 5) - read-only", true)
	ok("dash after: refusal keeps it open with the message", not d.close and d.err and d.message:find("read-only", 1, true))
	d = dash.after_action("busy -> opened split", false, "B9", "S1", fp)
	ok("dash after: a split closes it and focuses the split", d.close and d.focus_block == "B9")

	-- scan order
	local names = { "-home-u-repo", "-home-u-repo--worktrees-feat", "-w-other-place", "-x-unrelated" }
	local mf = { ["-w-other-place"] = { "/home/u/repo/.git" } }
	local picked = dash.repo_slugs("/home/u/repo/.git", "/home/u/repo/sub", names, function(n) return mf[n] end)
	ok("dash repo_slugs: repo folder, its worktrees and the manifest's folders", table.concat(picked, ",") == "-home-u-repo,-home-u-repo--worktrees-feat,-w-other-place")
	ok("dash repo_slugs: an unrelated folder is not picked", #dash.repo_slugs("/home/u/repo/.git", nil, { "-x-unrelated" }, function() return nil end) == 0)
	ok("dash repo root / slug / pwd", dash.repo_root("/a/b/.git") == "/a/b" and dash.repo_root("cwd:/a/c") == "/a/c" and dash.slug("/a/b.c_d") == "-a-b-c-d"
		and dash.pwd_path("file://host/Users/me/a%20b") == "/Users/me/a b" and dash.pwd_path("bogus") == nil)
	local scan_idx = index.new({ claude_dir = root .. "/tests/fixtures/multi" })
	scan_idx:scan(nil, { filter = function(path) return path:find("nothing-matches", 1, true) ~= nil end })
	ok("index: scan filter reads only accepted files", next(scan_idx:export()) == nil)
	scan_idx:scan()
	ok("index: scan without a filter reads the rest", next(scan_idx:export()) ~= nil)

	-- keys shared by every view (tui.common_key)
	local P = { rows = { { kind = "group", key = "g1", foldable = true, folded = false }, { kind = "session", key = "n:1" }, { kind = "session", key = "n:2" } }, sel = 1, folds = {}, filter = "", filtering = false }
	ok("keys: j moves down", tui.common_key(P, "j") and P.sel == 2 and P.selected_key == "n:1")
	tui.common_key(P, "G")
	ok("keys: G bottom, g top", P.sel == 3 and tui.common_key(P, "g") and P.sel == 1)
	tui.common_key(P, "h")
	ok("keys: h folds a group", P.folds.g1 == true)
	ok("keys: Esc without a filter is not consumed (the caller closes)", not tui.common_key(P, "esc") and not tui.common_key(P, "q") and not tui.common_key(P, "\r"))
	tui.common_key(P, "/")
	tui.common_key(P, "a")
	tui.common_key(P, "b")
	ok("keys: / starts a filter and typing edits it", P.filtering and P.filter == "ab")
	tui.common_key(P, "\127")
	ok("keys: backspace edits", P.filter == "a")
	tui.common_key(P, "q")
	ok("keys: q while typing is text", P.filter == "aq" and P.filtering)
	tui.common_key(P, "\r")
	ok("keys: Enter confirms the filter", not P.filtering and P.filter == "aq")
	ok("keys: Esc with a filter set clears it and is consumed", tui.common_key(P, "esc") and P.filter == "" and not tui.common_key(P, "esc"))
	P.filter = "x"
	tui.common_key(P, "/")
	tui.common_key(P, "esc")
	ok("keys: Esc while typing clears it", P.filter == "" and not P.filtering)

	-- frame: wide with the info column (golden), narrow, help
	local fx = index.new({ claude_dir = root .. "/tests/fixtures/chain" })
	fx:scan()
	local rr = repo.new({ no_git = true, map = repo.load_map(root .. "/tests/fixtures/chain/repo-map.json") })
	local t = tree.build(fx:export(), function(cwd) return rr:key(cwd) end, "/fx/repoA")
	local rows = render.rows(t, { expand = true, now = 1773100800, snippets = false, live = { ["33333333-3333-3333-3333-333333333333"] = { state = "busy" } } })
	local sel
	for i, r in ipairs(rows) do
		if r.kind == "session" and not sel then
			sel = i
		end
	end
	local function frame(cols, nrows, extra)
		local o = { cols = cols, rows = nrows, color = false, rows_r = rows, sel = sel, node = rows[sel].node, state = "busy", utc_offset = 0,
			header = dash.header({ repo = "/fx/repoA", label = "repoA", branch = "main", count = t.count, scanning = true }),
			footer = dash.footer({}, dash.layout(cols).width) }
		for k, v in pairs(extra or {}) do
			o[k] = v
		end
		return dash.frame(o)
	end
	local f100 = frame(100, 14)
	local fit = #f100.lines == 14
	for _, l in ipairs(f100.lines) do
		fit = fit and render.width(l) <= 99
	end
	ok("dash frame: 100x14 has exactly 14 lines, none wider than 99", fit)
	ok("dash frame: info column beside the tree", f100.lines[3]:find(" │ ", 1, true) and table.concat(f100.lines, "\n"):find("─ info ", 1, true))
	golden("dash_w100", table.concat(f100.lines, "\n") .. "\n")
	local f60 = frame(60, 14)
	local fit60 = #f60.lines == 14
	for _, l in ipairs(f60.lines) do
		fit60 = fit60 and render.width(l) <= 59
	end
	ok("dash frame: 60 columns is a single column, no info box", fit60 and not table.concat(f60.lines, "\n"):find("│", 1, true) and not table.concat(f60.lines, "\n"):find("─ info ", 1, true))
	local f60p = frame(60, 14, { show_info = true })
	ok("dash frame: narrow with p shows the info box", table.concat(f60p.lines, "\n"):find("─ info ", 1, true) ~= nil and #f60p.lines == 14)
	local fh = frame(100, 20, { show_help = true })
	ok("dash frame: help replaces the info column", table.concat(fh.lines, "\n"):find("─ keys ", 1, true) and table.concat(fh.lines, "\n"):find("close", 1, true))
	local fhide = frame(100, 14, { show_info = false })
	ok("dash frame: p hides the column", not table.concat(fhide.lines, "\n"):find("─ info ", 1, true))
	ok("dash header: pieces", dash.header({ repo = "k", label = "r", branch = "main", count = 3, scanning = true }) == "r · main · 3 sessions · scanning..."
		and dash.header({ repo = "k", label = "r", count = 1 }) == "r · 1 session" and dash.header({}):find("no repo", 1, true) ~= nil)
	ok("dash footer: hint fits", render.width(dash.footer_hint(99)) <= 99 and render.width(dash.footer_hint(31)) <= 31 and render.width(dash.footer_hint(59)) <= 59)
end

-- JSON / repo ---------------------------------------------------------------
do
	local v = json.decode('{"a":[1,2,{"b":null}],"c":"d\\u00e9"}')
	ok("json decode", v and v.a[2] == 2 and v.c == "dé")
	ok("json encode sorted + roundtrip", json.encode({ z = 1, a = { 1, 2 }, m = false }) == '{"a":[1,2],"m":false,"z":1}')
	ok("repo label", repo.label("/home/u/proj/.git") == "proj" and repo.label("cwd:/tmp/foo") == "foo")
	local r = repo.new()
	ok("repo: not a git dir -> cwd key", r:key("/nonexistent/dir") == "cwd:/nonexistent/dir")
end


-- Async machinery (line buffer, jobs, sched, live map/feed, async scan) -----------
do
	-- line buffering of chunked output
	local b = linebuf.new()
	local got = {}
	for _, c in ipairs({ "ab", "c\nde", "f\n\ng", "h\r\nij", "" }) do
		for _, l in ipairs(b:feed(c)) do
			got[#got + 1] = l
		end
	end
	ok("linebuf: lines across chunk boundaries, CRLF, empty lines", table.concat(got, "|") == "abc|def|gh" and b:flush() == "ij" and b:flush() == nil)
	local b2 = linebuf.new()
	local one = b2:feed("x\ny\nz")
	ok("linebuf: several lines in a chunk, partial kept", #one == 2 and one[2] == "y" and b2:flush() == "z")

	-- a fake process starter: runs the command at once (headless), hands the output
	-- over in small chunks, and reports running() = false from the second poll on.
	local spawned, killed = {}, {}
	local function fake_spawn(chunk_size, late)
		return function(argv, o)
			local r = sys.exec(argv, { cwd = o.cwd })
			if not r then
				return nil, "no exec"
			end
			local polls = 0
			local h = { pid = #spawned + 1 }
			spawned[#spawned + 1] = argv
			local text = r.stdout
			local pos = 1
			local function emit_all()
				while pos <= #text do
					o.on_stdout(text:sub(pos, pos + chunk_size - 1))
					pos = pos + chunk_size
				end
			end
			if not late then
				emit_all()
			end
			function h.running()
				polls = polls + 1
				if polls >= 2 and late and pos <= #text then
					emit_all() -- output that arrives after the process is gone, before the grace tick ends
				end
				return polls < 2
			end
			function h.result()
				return { ok = r.ok, code = r.code }
			end
			function h.kill()
				killed[#killed + 1] = h.pid
			end
			return h
		end
	end
	local function run_all(jobs, max)
		for _ = 1, max or 1000 do
			jobs:tick(8)
			jobs:drain(function() return true end)
			if jobs:busy() == 0 then
				return true
			end
		end
		return false
	end

	-- jobs: output, order, limits
	local jobs = jobs_mod.new({ spawn = fake_spawn(3), limits = { a = 1 }, default_limit = 2 })
	local lines, order = {}, {}
	jobs:submit({ kind = "a", argv = { "printf", "one\ntwo\nthree" }, on_line = function(l) lines[#lines + 1] = l end, on_done = function(res) order[#order + 1] = "first:" .. tostring(res.ok) end })
	jobs:submit({ kind = "a", argv = { "printf", "x\n" }, on_line = function(l) lines[#lines + 1] = l end, on_done = function() order[#order + 1] = "second" end })
	jobs:tick(8)
	ok("jobs: limit per kind keeps the second one queued", #spawned == 1 and jobs:busy("a") == 2)
	ok("jobs: finishes, lines complete (incl. the last one without newline), in order", run_all(jobs) and (function() table.sort(lines) return table.concat(lines, ",") == "one,three,two,x" end)() and table.concat(order, ",") == "first:true,second")
	-- late output after running() turned false is still delivered (grace tick)
	local jl = jobs_mod.new({ spawn = fake_spawn(4, true) })
	local late = {}
	jl:submit({ kind = "k", argv = { "printf", "alpha\nbeta\n" }, on_line = function(l) late[#late + 1] = l end })
	ok("jobs: output arriving after the process ended is not lost", run_all(jl) and table.concat(late, ",") == "alpha,beta")
	-- bounded drain
	local jb = jobs_mod.new({ spawn = fake_spawn(100) })
	local seen = 0
	jb:submit({ kind = "k", argv = { "printf", "1\n2\n3\n4\n5\n6\n" }, on_line = function() seen = seen + 1 end })
	jb:tick(); jb:tick()
	local left = 2
	jb:drain(function()
		left = left - 1
		return left >= 0
	end)
	ok("jobs: drain stops when time is up and resumes later", seen == 2 and jb:busy() == 1 and run_all(jb) and seen == 6)
	-- front of the queue, failure, kill_all
	local jf = jobs_mod.new({ spawn = fake_spawn(100), default_limit = 1 })
	local ran = {}
	for _, n in ipairs({ "x", "y" }) do
		jf:submit({ kind = "k", argv = { "printf", n }, on_line = function(l) ran[#ran + 1] = l end })
	end
	jf:submit({ kind = "k", argv = { "printf", "front" }, front = true, on_line = function(l) ran[#ran + 1] = l end })
	run_all(jf)
	ok("jobs: front jobs go first", table.concat(ran, ",") == "front,x,y")
	local failed
	local jx = jobs_mod.new({ spawn = fake_spawn(10) })
	jx:submit({ kind = "k", argv = { "sh", "-c", "exit 3" }, on_done = function(r) failed = r end })
	run_all(jx)
	ok("jobs: a failing command reports ok=false and the code", failed and failed.ok == false and failed.code == 3)
	local jk = jobs_mod.new({ spawn = fake_spawn(10, true) })
	local kdone
	jk:submit({ kind = "k", argv = { "printf", "a\n" }, on_done = function(r) kdone = r end })
	jk:submit({ kind = "k", argv = { "printf", "b\n" } })
	jk:tick()
	jk:kill_all()
	local after
	jk:submit({ kind = "k", argv = { "printf", "c\n" }, on_done = function(r) after = r end })
	ok("jobs: kill_all kills the running ones, drops the queue, later submits do nothing", #killed >= 1 and jk:busy() == 0 and after and after.killed == true and kdone == nil and #jk:pids() == 0)
	local js = jobs_mod.new({ spawn = function() return nil, "boom" end })
	local sres
	js:submit({ kind = "k", argv = { "x" }, on_done = function(r) sres = r end })
	run_all(js)
	ok("jobs: a command that cannot start ends with ok=false", sres and sres.ok == false and sres.err == "boom")

	-- sched
	local t = 0
	local function clk() return t end
	local q = sched.quiet(clk, 0.3)
	ok("sched.quiet: quiet at the start, not right after a key, quiet again after the window", q:is_quiet() and (function() q:touch() return not q:is_quiet() end)() and (function() t = t + 0.31 return q:is_quiet() end)())
	t = 100
	local d = sched.debounce(clk, 30)
	ok("sched.debounce: nothing to do until marked", d:due() == false)
	d:mark()
	ok("sched.debounce: due when marked and the interval has passed", d:due() == true)
	d:done()
	d:mark()
	ok("sched.debounce: not again within the interval, but forced at close", d:due() == false and d:due(true) == true)
	t = t + 31
	ok("sched.debounce: due again after the interval", d:due() == true)
	d:done()
	ok("sched.debounce: done clears it", d:due(true) == false)
	local g1, g2 = sched.gen(), sched.gen()
	local runs = 0
	local der = sched.derived({ g1, g2 }, function() runs = runs + 1 end, clk, 1)
	ok("sched.derived: runs the first time, not again until a dependency moves", der:update() and not der:update() and runs == 1)
	g2:bump()
	ok("sched.derived: min interval delays a rerun, force skips it", not der:update() and der:stale() and der:update(true) and runs == 2)
	g1:bump()
	t = t + 2
	ok("sched.derived: reruns after the interval", der:update() and runs == 3 and not der:update())
	local errs = {}
	local wq = sched.queue(function(m) errs[#errs + 1] = m end)
	local order2 = {}
	wq:push(function() order2[#order2 + 1] = 1 end)
	wq:push(function() error("bad") end)
	wq:push(function() order2[#order2 + 1] = 3 end)
	wq:push(function() order2[#order2 + 1] = 4 end)
	local allowed = 3
	local ran_n = wq:run(function() allowed = allowed - 1 return allowed >= 0 end)
	ok("sched.queue: runs units in order while there is time, errors reported, the rest waits", ran_n == 3 and #errs == 1 and wq:size() == 1 and table.concat(order2, ",") == "1,3")
	wq:run(function() return true end)
	ok("sched.queue: resumes where it stopped", wq:size() == 0 and table.concat(order2, ",") == "1,3,4")

	-- live map from events
	local lm = livemap.new()
	local need = lm:set_session("s1", { { block_id = "b1", window_id = "w1" }, { block_id = "b2", window_id = "w1" } })
	ok("livemap: new blocks need a probe", #need == 2 and lm.gen > 0)
	ok("livemap: process result sets the pids; same pids again changes nothing", lm:on_process("b1", "s1", { pid = 10 }, { { pid = 9 } }) == true and lm.blocks.b1.pids[9] and lm:on_process("b1", "s1", { pid = 10 }, { { pid = 9 } }) == false)
	local g = lm.gen
	ok("livemap: set_session keeps known pids and asks only for unprobed blocks", (function()
		local n = lm:set_session("s1", { { block_id = "b1", window_id = "w1" }, { block_id = "b2", window_id = "w1" } })
		return #n == 1 and n[1] == "b2" and lm.blocks.b1.pids[10] and lm.gen == g
	end)())
	ok("livemap: a process event of an unknown block is kept and flagged", lm:on_process("b9", "s1", { pid = 77 }) == "unknown" and lm.blocks.b9.pids[77] and lm:missing_windows()[1] == "s1")
	lm:set_session("s1", { { block_id = "b1", window_id = "w1" }, { block_id = "b2", window_id = "w2" } })
	ok("livemap: the view drops blocks that are not terminals of ours and follows moves", lm.blocks.b9 == nil and lm.blocks.b2.window_id == "w2")
	ok("livemap: block_closed and drop_session", lm:on_closed("b1") and not lm:on_closed("b1") and lm:drop_session("s1") and next(lm.blocks) == nil)

	-- live feed: sessions files read only when changed, ps guard, key files never opened
	local cdir = mktmp()
	sh("mkdir -p " .. cdir .. "/sessions")
	local me = tonumber(sh("echo $PPID"):match("%d+"))
	write(cdir .. "/sessions/" .. me .. ".json", json.encode({ pid = me, sessionId = "S-LIVE", status = "busy", kind = "interactive", cwd = "/x" }))
	write(cdir .. "/sessions/99998.json", json.encode({ pid = 99998, sessionId = "S-DEAD", status = "idle" }))
	write(cdir .. "/sessions/" .. me .. ".abcdef.key", "SECRET")
	local opened = {}
	local feed_jobs = jobs_mod.new({ spawn = fake_spawn(5) })
	local feed = livefeed.new({ jobs = feed_jobs, claude_dir = cdir, read_file = function(p)
		opened[#opened + 1] = p
		return sys.read_file(p)
	end })
	local res1
	feed:cycle(function(m) res1 = m end)
	ok("livefeed: a second cycle does not start while one runs", feed:cycle(function() end) == false)
	run_all(feed_jobs)
	ok("livefeed: live session found, dead pid dropped by the ps guard", res1 and res1["S-LIVE"] and res1["S-LIVE"].state == "busy" and res1["S-DEAD"] == nil)
	local key_opened = false
	for _, p in ipairs(opened) do
		key_opened = key_opened or p:find("%.key") ~= nil
	end
	ok("livefeed: *.key files are never opened", not key_opened and #opened == 2)
	local res2
	feed:cycle(function(m) res2 = m end)
	run_all(feed_jobs)
	ok("livefeed: unchanged files are not read again", res2 and res2["S-LIVE"] and #opened == 2)
	os.execute("sleep 1")
	write(cdir .. "/sessions/" .. me .. ".json", json.encode({ pid = me, sessionId = "S-LIVE", status = "idle" }))
	local res3
	feed:cycle(function(m) res3 = m end)
	run_all(feed_jobs)
	ok("livefeed: a changed file is read again", res3 and res3["S-LIVE"].state == "idle" and #opened == 3)
	ok("live: parse_ps and build (pid reuse guard)", (function()
		local started = live.parse_ps(" 12 Mon Feb  2 10:00:00 2026\n 13 Mon Feb  2 11:00:00 2026\n")
		local out = live.build({ { pid = 12, sessionId = "a", procStart = "Mon Feb  2 10:00:00 2026" }, { pid = 13, sessionId = "b", procStart = "Mon Feb  2 09:00:00 2026" }, { pid = 14, sessionId = "c" } }, started)
		return out.a and not out.b and not out.c
	end)())

	-- async scan gives the same index as the blocking one
	for _, case in ipairs({ "linear", "fork", "multi", "chain", "edit", "fanout", "truncated" }) do
		local cd = root .. "/tests/fixtures/" .. case
		local sync = index.new({ claude_dir = cd })
		sync:scan()
		local aj = jobs_mod.new({ spawn = fake_spawn(17), limits = { jq = 2 } })
		local async_idx = index.new({ claude_dir = cd })
		local finished, changes = false, 0
		async_idx:scan_async(aj, { parallel = 2, on_change = function() changes = changes + 1 end }, function() finished = true end)
		local done = run_all(aj, 5000) and finished
		ok("async scan == blocking scan: " .. case, done and stable(async_idx) == stable(sync) and changes > 0)
	end
	do
		-- subagent metas are read through the work queue, a few per unit
		local cd = root .. "/tests/fixtures/subagents"
		local sync = index.new({ claude_dir = cd })
		sync:scan()
		local aj = jobs_mod.new({ spawn = fake_spawn(17), limits = { jq = 2 } })
		local q = sched.queue()
		local ai = index.new({ claude_dir = cd })
		local fin = false
		ai:scan_async(aj, { queue = q }, function() fin = true end)
		for _ = 1, 5000 do
			aj:tick(8)
			aj:drain(function() return true end)
			q:run(function() return true end)
			if fin then break end
		end
		local na = 0
		for _ in pairs(ai.agents) do na = na + 1 end
		ok("async scan: subagent metas via the work queue == blocking scan", fin and na > 0 and stable(ai) == stable(sync))
	end
	do
		-- growth, a line cut in half, a failing jq, a filter
		local tmp = mktmp()
		sh("mkdir -p " .. tmp .. "/projects/-p && cp " .. root .. "/tests/fixtures/linear/projects/*/*.jsonl " .. tmp .. "/projects/-p/")
		local aj = jobs_mod.new({ spawn = fake_spawn(23), limits = { jq = 2 } })
		local ai = index.new({ claude_dir = tmp })
		local function scan_a(opts)
			local fin
			ai:scan_async(aj, opts or {}, function(ch, ok2) fin = { ch, ok2 } end)
			run_all(aj, 5000)
			return fin
		end
		local first = scan_a({ filter = function() return false end })
		ok("async scan: a filter that accepts nothing reads nothing", first and first[2] == true and next(ai.files) == nil)
		scan_a()
		local file = sh("ls " .. tmp .. "/projects/-p/*.jsonl"):match("[^\n]+")
		local before = ai:dump().files[file].offset
		append(file, '{"type":"user","uuid":"u-new","timestamp":"2026-03-01T00:00:00.000Z","message":{"role":"user","content":"x"}')
		scan_a()
		ok("async scan: a half-written last line is not consumed", ai:dump().files[file].offset == before)
		append(file, "}\n")
		local g0 = ai.files[file].s.n
		scan_a()
		ok("async scan: the finished line is read once the file grows", ai.files[file].s.n == g0 + 1 and ai.files[file].offset > before)
		local fresh = index.new({ claude_dir = tmp })
		fresh:scan()
		ok("async scan: incremental == fresh blocking scan", stable(ai) == stable(fresh))
		-- a failing job leaves the entry as it was and is not retried at the same size
		local bad_jobs = jobs_mod.new({ spawn = function(argv, o)
			local h = fake_spawn(10)(argv[1] == "/bin/sh" and { "sh", "-c", "exit 1" } or argv, o)
			return h
		end, limits = { jq = 2 } })
		local snap = ai:dump().files[file].offset
		append(file, '{"type":"user","uuid":"u-new2","timestamp":"2026-03-02T00:00:00.000Z","message":{"role":"user","content":"y"}}\n')
		local fin
		ai:scan_async(bad_jobs, {}, function(ch, ok2) fin = ok2 end)
		run_all(bad_jobs, 5000)
		ok("async scan: a failed read keeps the old entry (offset unmoved)", ai:dump().files[file].offset == snap and ai.failed[file] ~= nil)
		scan_a()
		ok("async scan: a read that failed is not retried while the file keeps its size", ai:dump().files[file].offset == snap and ai.failed[file] ~= nil)
		append(file, '{"type":"user","uuid":"u-new3","timestamp":"2026-03-03T00:00:00.000Z","message":{"role":"user","content":"z"}}\n')
		scan_a()
		local fresh2 = index.new({ claude_dir = tmp })
		fresh2:scan()
		ok("async scan: once the file grows it is read again and matches a fresh scan", ai.files[file].offset > snap and ai.failed[file] == nil and stable(ai) == stable(fresh2))
	end

	-- repo resolution through jobs, coalesced
	local rj = jobs_mod.new({ spawn = fake_spawn(5), limits = { git = 2 } })
	local rr = repo.new()
	local k1, k2, k3
	local n0 = #spawned
	rr:resolve_async(rj, "/nonexistent/dir", {}, function(k) k1 = k end)
	rr:resolve_async(rj, "/nonexistent/dir", {}, function(k) k2 = k end)
	rr:resolve_async(rj, root, {}, function(k) k3 = k end)
	ok("repo.resolve_async: one command per cwd, resolving() counts", #(function() rj:tick(8) return spawned end)() - n0 == 2 and rr:resolving() == 2)
	run_all(rj)
	ok("repo.resolve_async: answers match key() and every callback runs", k1 == "cwd:/nonexistent/dir" and k2 == k1 and k3 == rr:key(root) and rr:resolving() == 0)
	local hit
	rr:resolve_async(rj, "/nonexistent/dir", {}, function(k) hit = k end)
	ok("repo.resolve_async: a memoised cwd answers at once", hit == k1)

	-- the rows are rebuilt only when marked
	local P = { rows = {}, live = {}, folds = {}, filter = "", tree = nil, rows_dirty = true }
	ok("tui.ensure_rows: rebuilds once when dirty, not again until marked", tui.ensure_rows(P, 0, 0) == true and tui.ensure_rows(P, 0, 0) == false and (function() P.rows_dirty = true return tui.ensure_rows(P, 0, 0) end)())
	local P2 = { rows = {}, sel = 1, folds = {}, filter = "", filtering = false }
	tui.common_key(P2, "j")
	local moved_clean = not P2.rows_dirty
	tui.common_key(P2, "/")
	ok("tui.common_key: moving keeps the rows, folding/filter marks them stale", moved_clean and P2.rows_dirty == true)
end

-- Per-folder cache: manifest + shards -----------------------------------------------
do
	local P_ID = "11111111-1111-4111-8111-111111111111" -- the fork parent, in folder -fx-repoP
	local C_ID = "22222222-2222-4222-8222-222222222222" -- the fork, in folder -fx-repoA
	local tmp = mktmp()
	local cd = tmp .. "/claude"
	local fxdir = root .. "/tests/fixtures/fork/projects/-fx-repoA"
	sh("mkdir -p " .. cd .. "/projects/-fx-repoP " .. cd .. "/projects/-fx-repoA " .. tmp .. "/state")
	sh(string.format("sed 's#/fx/repoA#/fx/repoP#g' %s/%s.jsonl > %s/projects/-fx-repoP/%s.jsonl", fxdir, P_ID, cd, P_ID))
	sh(string.format("cp %s/%s.jsonl %s/33333333-3333-4333-8333-333333333333.jsonl %s/projects/-fx-repoA/", fxdir, C_ID, fxdir, cd))
	local function repo_of(cwd) return cwd end -- every cwd is its own repo
	local function logged_store(dirpath)
		local st = state.open(dirpath)
		st.log = {}
		local w = st.write
		st.write = function(self, name, ...)
			self.log[#self.log + 1] = name
			return w(self, name, ...)
		end
		return st
	end
	local function counting_exec()
		local n = { jq = 0 }
		return n, function(argv, opts)
			if argv[1] == "/bin/sh" and tostring(argv[3] or ""):find("jq", 1, true) then
				n.jq = n.jq + 1
			end
			return sys.exec(argv, opts)
		end
	end
	local function popup(st, slugs, ex)
		local idx = index.new({ claude_dir = cd, exec = ex })
		local c = cache_mod.new(st, { claude_dir = cd })
		c:load_manifest()
		for _, slug in ipairs(slugs) do
			c:load_shard(idx, slug)
		end
		return idx, c
	end
	local function save(idx, c)
		for _, it in ipairs(c:plan_save(idx, repo_of)) do
			it.fn()
		end
	end

	-- two popups started before either saved; each writes only its own shard
	local st = logged_store(tmp .. "/state")
	local ia, ca = popup(st, {})
	local ip, cp = popup(st, {})
	ia:scan(nil, { slugs = { "-fx-repoA" } })
	ip:scan(nil, { slugs = { "-fx-repoP" } })
	save(ip, cp)
	save(ia, ca)
	local logged = table.concat(st.log, ",")
	ok("cache: each popup writes only its own shard", logged:find("projects/-fx-repoP.json", 1, true) and logged:find("projects/-fx-repoA.json", 1, true) and select(2, logged:gsub("projects/", "")) == 2)
	local m = st:read("manifest.json")
	ok("cache: manifest merge keeps both writers' sessions and slugs", m.sessions[P_ID] == "-fx-repoP" and m.sessions[C_ID] == "-fx-repoA" and m.slugs["-fx-repoP"] and m.slugs["-fx-repoA"]
		and m.slugs["-fx-repoA"].repos[1] == "/fx/repoA")
	ok("cache: shard file names are safe", cache_mod.shard_name("-a/b c") == "projects/-a%2fb%20c.json")

	-- conflicting key: the last writer wins; unrelated keys survive
	local cx = cache_mod.new(st, { claude_dir = cd })
	cx:load_manifest()
	cx:note_sessions("-fx-repoA", { C_ID })
	cx.manifest.sessions[C_ID] = "-fx-other"
	cx.dirty_sessions[C_ID] = true
	cx.manifest.sessions["new-id"] = "-fx-other"
	cx.dirty_sessions["new-id"] = true
	for _, it in ipairs(cx:plan_save(index.new({ claude_dir = cd }), repo_of)) do it.fn() end
	local m2 = st:read("manifest.json")
	ok("cache: manifest conflict is last-writer-wins per key, the rest is kept", m2.sessions[C_ID] == "-fx-other" and m2.sessions["new-id"] == "-fx-other" and m2.sessions[P_ID] == "-fx-repoP")
	-- put the right mapping back
	local cy = cache_mod.new(st, { claude_dir = cd })
	cy:load_manifest()
	cy.manifest.sessions[C_ID] = "-fx-repoA"
	cy.dirty_sessions[C_ID] = true
	cy.manifest.sessions["new-id"] = nil
	cy.dirty_sessions["new-id"] = true
	for _, it in ipairs(cy:plan_save(index.new({ claude_dir = cd }), repo_of)) do it.fn() end

	-- shard selection: a popup in /fx/repoA loads only its folder
	local names = { "-fx-repoA", "-fx-repoP" }
	local n_exec, ex = counting_exec()
	local c3 = cache_mod.new(st, { claude_dir = cd })
	ok("cache: manifest is found", c3:load_manifest())
	local picked = dash.repo_slugs("/fx/repoA", "/fx/repoA", c3:slug_names(), function(n) return c3:slug_repos(n) end)
	ok("cache: shard selection for a repo", table.concat(picked, ",") == "-fx-repoA" and table.concat(c3:slug_names(), ",") == table.concat(names, ","))
	local i3 = index.new({ claude_dir = cd, exec = ex })
	for _, slug in ipairs(picked) do c3:load_shard(i3, slug) end
	ok("cache: only the repo's shard was read", c3.read_shards == 1 and i3.loaded["-fx-repoA"] and not i3.loaded["-fx-repoP"])
	local before = stable(i3)
	i3:scan(nil, { slugs = picked })
	ok("cache: a warm scan of the folder reads nothing and changes nothing", n_exec.jq == 0 and stable(i3) == before and #i3:dirty_slugs() == 0)

	-- cross-repo fork: ghost until the manifest-found shard is loaded lazily
	local sess = i3:export()
	local function tree_of(sessions)
		return tree.build(sessions, repo_of, "/fx/repoA")
	end
	local function find_node(t, id)
		local function walk(list)
			for _, n in ipairs(list) do
				if n.id == id then return n end
				local f = walk(n.children or {})
				if f then return f end
			end
		end
		for _, b in ipairs(t.branches or t.groups or {}) do
			local f = walk(b.children or b.sessions or b.roots or {})
			if f then return f end
		end
		return walk(t.roots or {})
	end
	local ghost0 = find_node(tree_of(sess), C_ID)
	ok("cache: before the lazy load the parent is a ghost (missing)", ghost0 and ghost0.ghost and ghost0.ghost.reason == "missing")
	local want = c3:wanted(sess)
	ok("cache: the manifest says where the referenced parent is", #want == 1 and want[1].id == P_ID and want[1].slug == "-fx-repoP")
	ok("cache: lazy shard load", c3:load_shard(i3, want[1].slug) and i3:export()[P_ID] ~= nil and n_exec.jq == 0)
	ok("cache: the lazily loaded parent is known (other repo)", (function()
		local n = find_node(tree_of(i3:export()), C_ID)
		return n and n.ghost and n.ghost.reason == "other repo"
	end)())
	ok("cache: nothing more wanted after the load", #c3:wanted(i3:export()) == 0)
	ok("cache: lazily loaded shard is not dirty", #i3:dirty_slugs() == 0)

	-- unknown parent (not in the manifest): stays a ghost, nothing wanted
	local i4, c4 = popup(st, { "-fx-repoA" })
	c4.manifest.sessions[P_ID] = nil
	ok("cache: unknown parent is not looked up and stays missing", #c4:wanted(i4:export()) == 0 and (function()
		local n = find_node(tree_of(i4:export()), C_ID)
		return n and n.ghost and n.ghost.reason == "missing"
	end)())

	-- dirty-only saves
	st.log = {}
	save(i3, c3)
	ok("cache: nothing dirty, nothing written", #st.log == 0)
	local af = cd .. "/projects/-fx-repoA/33333333-3333-4333-8333-333333333333.jsonl"
	append(af, '{"type":"ai-title","aiTitle":"Dirty one"}\n')
	i3:scan(nil, { slugs = picked })
	ok("cache: a changed file marks only its folder dirty", table.concat(i3:dirty_slugs(), ",") == "-fx-repoA")
	save(i3, c3)
	ok("cache: only the dirty shard is written", table.concat(st.log, ",") == "projects/-fx-repoA.json" and #i3:dirty_slugs() == 0)
	local i5 = popup(st, { "-fx-repoA" })
	ok("cache: the saved shard round-trips", i5:export()["33333333-3333-4333-8333-333333333333"].ai == "Dirty one")
	-- a repo resolved later changes the manifest only
	st.log = {}
	local c6 = cache_mod.new(st, { claude_dir = cd })
	c6:load_manifest()
	save(i5, c6)
	ok("cache: manifest alone is rewritten only when its content changed", #st.log == 0)

	-- incremental (restart per step, per shard) equals full
	for _, case in ipairs({ "fork", "multi", "chain", "edit" }) do
		local src = root .. "/tests/fixtures/" .. case
		local t2 = mktmp()
		local files = sh("cd " .. src .. " && find projects -name '*.jsonl'"):gmatch("[^\n]+")
		local full, slugset = {}, {}
		for rel in files do
			full[rel] = sys.read_file(src .. "/" .. rel)
			sh("mkdir -p " .. t2 .. "/" .. rel:match("^(.*)/[^/]+$"))
			slugset[rel:match("^projects/([^/]+)/")] = true
		end
		local slug_list = {}
		for sl in pairs(slugset) do slug_list[#slug_list + 1] = sl end
		table.sort(slug_list)
		local snap, last = {}, {}
		for step = 1, 3 do
			for rel, data in pairs(full) do
				write(t2 .. "/" .. rel, data:sub(1, step == 3 and #data or math.floor(#data * step * 0.37)))
			end
			for _, sl in ipairs(slug_list) do
				local ix = index.new({ claude_dir = t2 })
				if snap[sl] then ix:load(json.decode(snap[sl]), sl) end
				ix:scan(nil, { slugs = { sl } })
				snap[sl], last[sl] = json.encode_fast(ix:dump(sl)), ix
			end
		end
		local merged = {}
		for _, sl in ipairs(slug_list) do
			for id, e in pairs(last[sl]:export()) do
				e.mtime = nil
				merged[id] = e
			end
		end
		ok("cache: shard-by-shard incremental equals full: " .. case, json.encode(merged) == export_of(src))
	end
	ok("json: encode_fast falls back to the sorted encoder outside Rex", json.encode_fast({ b = 1, a = { 2 } }) == '{"a":[2],"b":1}')

	-- migration from the old single file
	local t3 = mktmp()
	sh("mkdir -p " .. t3 .. "/state")
	local old = index.new({ claude_dir = cd })
	old:scan()
	local legacy = old:dump()
	legacy.version = 2
	local st3 = state.open(t3 .. "/state")
	st3:write("index-cache.json", legacy)
	local c7 = cache_mod.new(st3, { claude_dir = cd })
	ok("migrate: the old file is split once", c7:migrate(repo_of) == "split")
	ok("migrate: old file removed, shards and manifest written", sys.read_file(st3:path("index-cache.json")) == nil
		and sys.read_file(st3:path("projects/-fx-repoA.json")) ~= nil and sys.read_file(st3:path("projects/-fx-repoP.json")) ~= nil)
	local c8 = cache_mod.new(st3, { claude_dir = cd })
	ok("migrate: the manifest knows sessions and repos", c8:load_manifest() and c8:slug_of_session(P_ID) == "-fx-repoP" and c8:slug_repos("-fx-repoP")[1] == "/fx/repoP")
	local i8 = index.new({ claude_dir = cd })
	c8:load_shard(i8, "-fx-repoA")
	c8:load_shard(i8, "-fx-repoP")
	ok("migrate: shards hold what the old file held", stable(i8) == stable(old))
	ok("migrate: nothing to do the second time", c8:migrate(repo_of) == nil)
	local c9 = cache_mod.new(state.open(t3 .. "/state2"), { claude_dir = cd })
	sh("mkdir -p " .. t3 .. "/state2")
	c9.store:write("index-cache.json", { version = 1, files = {} })
	ok("migrate: an old file of another version is dropped", c9:migrate(repo_of) == "dropped" and sys.read_file(c9.store:path("index-cache.json")) == nil)
	sh("rm -rf " .. tmp .. " " .. t3)
end


-- Mouse: SGR parsing, key reader, hit test and click decisions -------------------
do
	local function ev(body) return mouse.parse(body) end
	local e = ev("<0;12;34M")
	ok("mouse.parse: left press", e and e.kind == "press" and e.button == 0 and e.x == 12 and e.y == 34)
	e = ev("<0;12;34m")
	ok("mouse.parse: release", e and e.kind == "release" and e.button == 0)
	e = ev("<2;1;1M")
	ok("mouse.parse: right button", e.kind == "press" and e.button == 2)
	e = ev("<64;5;6M")
	ok("mouse.parse: wheel up", e.kind == "wheel" and e.dir == -1 and e.x == 5 and e.y == 6)
	ok("mouse.parse: wheel down", ev("<65;5;6M").dir == 1)
	ok("mouse.parse: wheel with ctrl keeps the wheel", ev("<80;5;6M").kind == "wheel" and ev("<80;5;6M").ctrl)
	ok("mouse.parse: motion", ev("<32;5;6M").kind == "motion")
	ok("mouse.parse: big coordinates", ev("<0;1000;1000M").x == 1000)
	ok("mouse.parse: junk is nil", ev("A") == nil and ev("<0;1M") == nil and ev("<x;1;1M") == nil and ev("") == nil)

	-- the key reader: bytes come from io.read; arrows and Esc are unchanged
	local real_read, real_rex = io.read, rawget(_G, "rex")
	rex = { sleep = function() end }
	local function reader(str)
		local pos = 0
		io.read = function()
			pos = pos + 1
			if pos > #str then return nil end
			return str:sub(pos, pos)
		end
	end
	local function keys_of(str)
		reader(str)
		local out = {}
		while true do
			local k = io.read(1)
			if not k then break end
			out[#out + 1] = tui.key_of(k)
		end
		return out
	end
	local k = keys_of("\27[A\27[B\27[C\27[D")
	ok("tui.key_of: arrows still parse", k[1] == "up" and k[2] == "down" and k[3] == "right" and k[4] == "left")
	k = keys_of("\27")
	ok("tui.key_of: a bare Esc", #k == 1 and k[1] == "esc")
	k = keys_of("j\27[<0;12;34Mk\27[<65;5;6M\27[<0;12;34m")
	ok("tui.key_of: mouse reports between keys", k[1] == "j" and type(k[2]) == "table" and k[2].kind == "press" and k[2].x == 12 and k[3] == "k"
		and k[4].kind == "wheel" and k[5].kind == "release" and #k == 5)
	k = keys_of("\27[<64;100;45M\27")
	ok("tui.key_of: Esc right after a report is still Esc", k[1].kind == "wheel" and k[2] == "esc")
	k = keys_of("\27[1;5Cq")
	ok("tui.key_of: other sequences are swallowed", k[1] == nil and k[2] == "q" or (#k == 1 and k[1] == "q"))
	-- poll_keys routes reports to on_mouse
	reader("a\27[<0;3;4Mb")
	local got_keys, got_mouse = {}, {}
	local n = tui.poll_keys(function(x) got_keys[#got_keys + 1] = x end, nil, function(m) got_mouse[#got_mouse + 1] = m end)
	ok("tui.poll_keys: keys and mouse reports are separated", n == 3 and table.concat(got_keys) == "ab" and #got_mouse == 1 and got_mouse[1].y == 4)
	io.read = real_read
	rex = real_rex
	ok("mouse on/off sequences", mouse.ON:find("?1000h", 1, true) and mouse.ON:find("?1006h", 1, true) and mouse.OFF:find("?1000l", 1, true) and mouse.OFF:find("?1006l", 1, true))

	-- hit test on a real frame: wide and narrow, scrolled
	local idx = index.new({ claude_dir = root .. "/tests/fixtures/subagents" })
	idx:scan()
	local t = tree.build(idx:export(), function() return "R" end, "R")
	local rows = render.rows(t, { now = 0 })
	local function frame(cols, rows_h, sel, scroll, fl)
		return dash.frame({ cols = cols, rows = rows_h, color = false, header = "h", footer = dash.footer({}, dash.layout(cols).width),
			rows_r = fl or rows, sel = sel, scroll = scroll, show_info = false })
	end
	local f = frame(100, 20, 1, 0)
	ok("frame geo: top, body height, tree width", f.geo.top == 2 and f.geo.body_h == 18 and f.geo.tree_w == dash.layout(100).tree_w and f.geo.scroll == 0)
	local fn = frame(50, 20, 1, 0)
	ok("frame geo: narrow layout uses the whole width", fn.geo.tree_w == 49)
	ok("mouse.row_at: lines map to rows", mouse.row_at(f.geo, #rows, 2) == 1 and mouse.row_at(f.geo, #rows, 3) == 2
		and mouse.row_at(f.geo, #rows, 1) == nil and mouse.row_at(f.geo, #rows, 2 + #rows) == nil and mouse.row_at(f.geo, #rows, 2 + 18) == nil)
	local g = { top = 2, body_h = 5, tree_w = 40, scroll = 10 }
	ok("mouse.row_at: scroll offset", mouse.row_at(g, 30, 2) == 11 and mouse.row_at(g, 30, 6) == 15 and mouse.row_at(g, 30, 7) == nil and mouse.row_at(g, 12, 5) == nil)

	-- rows for decisions: group (depth 0), session, agents group (folded), another session
	local R = {
		{ kind = "group", key = "g:main", depth = 0, foldable = true, folded = false },
		{ kind = "session", key = "n:1", depth = 1, foldable = true, folded = false },
		{ kind = "agents", key = "a:1", depth = 2, foldable = true, folded = true },
		{ kind = "ghost", depth = 1 },
		{ kind = "session", key = "n:2", depth = 1, foldable = false, folded = false },
	}
	ok("render.marker_col by depth", render.marker_col(R[1]) == 1 and render.marker_col(R[2]) == 2 and render.marker_col(R[3]) == 4)
	local geo = { top = 2, body_h = 10, tree_w = 40, scroll = 0 }
	local function press(x, y) return { kind = "press", button = 0, x = x, y = y } end
	local a, last = mouse.decide(press(10, 3), geo, R, 1, nil, 100)
	ok("click: another row selects", a.act == "select" and a.row == 2 and last.key == "n:1")
	a = mouse.decide(press(10, 3), geo, R, 2, nil, 100)
	ok("click: the selected row opens (what Enter does)", a.act == "open" and a.row == 2)
	a, last = mouse.decide(press(10, 6), geo, R, 1, { key = "n:2", t = 99.8 }, 100)
	ok("click: a double click within 400 ms opens", a.act == "open" and a.row == 5)
	a = mouse.decide(press(10, 6), geo, R, 1, { key = "n:2", t = 99.0 }, 100)
	ok("click: a slow second click only selects", a.act == "select")
	a = mouse.decide(press(10, 6), geo, R, 1, { key = "n:1", t = 99.9 }, 100)
	ok("click: a quick click on another row only selects", a.act == "select")
	a = mouse.decide(press(2, 3), geo, R, 1, nil, 100)
	ok("click: the fold glyph toggles (marker column)", a.act == "fold" and a.row == 2)
	a = mouse.decide(press(1, 2), geo, R, 1, nil, 100)
	ok("click: the fold glyph of a depth 0 group", a.act == "fold" and a.row == 1)
	a = mouse.decide(press(4, 4), geo, R, 1, nil, 100)
	ok("click: the fold glyph at depth 2", a.act == "fold" and a.row == 3)
	a = mouse.decide(press(2, 6), geo, R, 1, nil, 100)
	ok("click: a leaf has no fold glyph", a.act == "select")
	a = mouse.decide(press(5, 3), geo, R, 1, nil, 100)
	ok("click: right of the glyph is the row", a.act == "select")
	ok("click: a ghost row does nothing", mouse.decide(press(10, 5), geo, R, 1, nil, 100) == nil)
	ok("click: header and footer do nothing", mouse.decide(press(10, 1), geo, R, 1, nil, 100) == nil and mouse.decide(press(10, 12), geo, R, 1, nil, 100) == nil)
	ok("click: below the last row does nothing", mouse.decide(press(10, 9), geo, R, 1, nil, 100) == nil)
	ok("click: the info column and separator do nothing", mouse.decide(press(41, 3), geo, R, 1, nil, 100) == nil and mouse.decide(press(80, 3), geo, R, 1, nil, 100) == nil)
	ok("click: right button, release and motion do nothing", mouse.decide({ kind = "press", button = 2, x = 5, y = 3 }, geo, R, 1, nil, 100) == nil
		and mouse.decide({ kind = "release", button = 0, x = 5, y = 3 }, geo, R, 1, nil, 100) == nil
		and mouse.decide({ kind = "motion", button = 0, x = 5, y = 3 }, geo, R, 1, nil, 100) == nil)
	a = mouse.decide(press(10, 3), geo, R, 2, nil, 100, { filtering = true })
	ok("click: while filtering a click only selects", a.act == "select")
	a = mouse.decide({ kind = "wheel", dir = 1, x = 90, y = 1 }, geo, R, 1, nil, 100)
	ok("wheel: down 3 rows, anywhere", a.act == "scroll" and a.delta == 3)
	a = mouse.decide({ kind = "wheel", dir = -1, x = 1, y = 1 }, geo, R, 1, nil, 100)
	ok("wheel: up 3 rows", a.act == "scroll" and a.delta == -3)
	ok("wheel: horizontal does nothing", mouse.decide({ kind = "wheel", dir = 0, x = 1, y = 1 }, geo, R, 1, nil, 100) == nil)

	-- scrolled and filtered rows through the real frame and selection moves
	local many = {}
	for i = 1, 40 do many[i] = { kind = "session", key = "n:" .. i, id = tostring(i), depth = 1, marker = " ", title = "t" .. i, foldable = false, folded = false } end
	local fm = frame(100, 12, 30, 0, many)
	ok("scrolled frame: geo follows the selection", fm.geo.scroll > 0 and mouse.row_at(fm.geo, #many, 2) == fm.geo.scroll + 1)
	local P = { rows = many, sel = 5, selected_key = "n:5", dirty = false }
	tui.wheel(P, 3)
	ok("tui.wheel: moves the selection by 3", P.sel == 8 and P.selected_key == "n:8" and P.dirty)
	tui.wheel(P, -3)
	ok("tui.wheel: up 3", P.sel == 5)
	tui.wheel(P, -3)
	tui.wheel(P, -3)
	ok("tui.wheel: stops at the top", P.sel == 1)
	P.sel = 39
	tui.wheel(P, 3)
	ok("tui.wheel: stops at the bottom", P.sel == 40)
	P.rows = { { kind = "session", key = "a" }, { kind = "ghost" }, { kind = "ghost" }, { kind = "ghost" }, { kind = "session", key = "b" } }
	P.sel = 1
	tui.wheel(P, 3)
	ok("tui.wheel: skips ghost rows", P.sel == 5)
end

-- Persistent folds ---------------------------------------------------------------
do
	local function build(case)
		local idx = index.new({ claude_dir = root .. "/tests/fixtures/" .. case })
		idx:scan()
		return tree.build(idx:export(), function() return "R" end, "R")
	end
	local function keyset(t)
		local s = {}
		for k in pairs(folds_mod.live_keys(t)) do s[k] = true end
		return s
	end
	local ts, tc, te = build("subagents"), build("chain"), build("edit")
	local ks, kc, ke = keyset(ts), keyset(tc), keyset(te)
	local kinds = function(set) local c = {} for k in pairs(set) do c[k:sub(1, 2)] = (c[k:sub(1, 2)] or 0) + 1 end return c end
	ok("fold keys: branch group, session, subagents and agent rows", kinds(ks)["g:"] and kinds(ks)["n:"] and kinds(ks)["a:"] and kinds(ks)["x:"])
	ok("fold keys: earlier chain and segment rows", kinds(kc)["e:"] and kinds(kc)["s:"])
	ok("fold keys: rewind rows", kinds(ke)["b:"])
	local again = keyset(build("subagents"))
	local same = true
	for k in pairs(ks) do same = same and again[k] end
	for k in pairs(again) do same = same and ks[k] end
	ok("fold keys: identical across rebuilds", same)
	local sid
	for k in pairs(ks) do if k:sub(1, 2) == "n:" then sid = k:sub(3) end end
	ok("fold keys: formats", ks["a:" .. sid] and sid:match("^[%w%-]+$") ~= nil)
	-- defaults agree with the rows
	local agree = true
	for _, t in ipairs({ ts, tc, te }) do
		for _, r in ipairs(render.rows(t, { expand = true })) do
			if r.key then agree = agree and (folds_mod.default_folded(r.key) == (r.default_fold == true)) end
		end
	end
	ok("folds.default_folded matches the rows' defaults", agree)

	local tmp = mktmp()
	local st = state.open(tmp)
	local f1 = folds_mod.new(st)
	f1:load()
	local R = "/x/repo/.git"
	local t1 = f1:get(R)
	ok("folds: nothing changed is not dirty", not f1:dirty() and f1:save() == 0 and sys.read_file(st:path("folds.json")) == nil)
	t1["a:s1"] = false -- unfold subagents (deviation)
	t1["e:s1"] = true -- already the default: not a deviation
	t1["n:s1"] = true -- fold a session (deviation)
	t1["n:s2"] = false -- already the default
	ok("folds: a change is dirty", f1:dirty())
	ok("folds: save writes", f1:save() > 0 and not f1:dirty())
	local disk = json.decode(sys.read_file(st:path("folds.json")))
	ok("folds: only deviations are stored", disk[R]["a:s1"] == false and disk[R]["n:s1"] == true and disk[R]["e:s1"] == nil and disk[R]["n:s2"] == nil)
	-- round trip: another process applies it to its rows
	local f2 = folds_mod.new(st)
	f2:load()
	local t2 = f2:get(R)
	ok("folds: load and get round trip", t2["a:s1"] == false and t2["n:s1"] == true and not f2:dirty())
	local rowsx = render.rows(ts, { folds = f2:get("/other"), now = 0 })
	local rows_default = render.rows(ts, { folds = {}, now = 0 })
	ok("folds: an unseen repo has the defaults", #rowsx == #rows_default)
	local fold_by = { }
	local ft = {}
	ft["n:" .. sid] = true
	local rows_folded = render.rows(ts, { folds = ft, now = 0 })
	ok("folds: applying a stored fold hides the children", #rows_folded < #rows_default)
	-- unfold back to the default: the entry disappears
	t2["a:s1"] = true
	t2["n:s1"] = false
	ok("folds: back to defaults is a change", f2:dirty())
	f2:save()
	ok("folds: the repo entry is removed when empty", json.decode(sys.read_file(st:path("folds.json")))[R] == nil)

	-- pruning
	local f3 = folds_mod.new(st)
	f3:load()
	local t3 = f3:get(R)
	t3["a:" .. sid] = false
	t3["n:gone"] = true
	t3["e:gone"] = false
	f3:save({ [R] = ks })
	local d3 = json.decode(sys.read_file(st:path("folds.json")))[R]
	ok("folds: nodes that no longer exist are pruned", d3["a:" .. sid] == false and d3["n:gone"] == nil and d3["e:gone"] == nil and t3["n:gone"] == nil)
	local f3b = folds_mod.new(st)
	f3b:load()
	f3b:get(R)["n:gone2"] = true
	f3b:save() -- no live set (tree incomplete): nothing is pruned
	ok("folds: no pruning without a complete tree", json.decode(sys.read_file(st:path("folds.json")))[R]["n:gone2"] == true)

	-- two writers, different repos, loaded before either saved
	local w1, w2 = folds_mod.new(st), folds_mod.new(st)
	w1:load()
	w2:load()
	w1:get("/repo/A")["n:a"] = true
	w2:get("/repo/B")["n:b"] = true
	w1:save()
	w2:save()
	local dm = json.decode(sys.read_file(st:path("folds.json")))
	ok("folds: two writers merge per repo", dm["/repo/A"]["n:a"] == true and dm["/repo/B"]["n:b"] == true and dm[R] ~= nil)
	-- a writer does not resurrect or overwrite repos it did not change
	local w3 = folds_mod.new(st)
	w3:load()
	w3:get("/repo/A") -- read only
	w1:get("/repo/A")["n:a"] = nil
	w1:save()
	w3:save()
	dm = json.decode(sys.read_file(st:path("folds.json")))
	ok("folds: an unchanged repo is not rewritten by a stale process", dm["/repo/A"] == nil and dm["/repo/B"] ~= nil)

	-- caps
	local c = folds_mod.new(st)
	c:load()
	local big = c:get("/big")
	for i = 1, folds_mod.MAX_PER_REPO + 50 do big[string.format("n:%05d", i)] = true end
	c:save()
	local cnt = 0
	for _ in pairs(json.decode(sys.read_file(st:path("folds.json")))["/big"]) do cnt = cnt + 1 end
	ok("folds: per-repo cap", cnt == folds_mod.MAX_PER_REPO)
	local old_total = folds_mod.MAX_TOTAL
	folds_mod.MAX_TOTAL = 402
	local c2 = folds_mod.new(st)
	c2:load()
	c2:get("/repo/C")["n:c"] = true
	c2:save()
	dm = json.decode(sys.read_file(st:path("folds.json")))
	ok("folds: total cap drops other repos, keeps the one written", dm["/repo/C"] ~= nil and dm["/big"] == nil)
	folds_mod.MAX_TOTAL = old_total
	-- invalid file counts as empty
	sys.write_atomic(st:path("folds.json"), "{not json")
	local bad = folds_mod.new(st)
	bad:load()
	ok("folds: an invalid file is empty", next(bad.disk) == nil and next(bad:get(R)) == nil)
	sh("rm -rf " .. tmp)

	-- state= argument
	local d, err = state.check_arg("")
	ok("state=: empty is an error", d == nil and err ~= nil)
	d, err = state.check_arg("/tmp/x")
	ok("state=: a folder is accepted, absent is nil without error", d == "/tmp/x" and err == nil and state.check_arg(nil) == nil and select(2, state.check_arg(nil)) == nil)

	-- claude_dir= argument
	d, err = state.check_claude_arg("")
	ok("claude_dir=: empty is an error", d == nil and err ~= nil)
	d, err = state.check_claude_arg("true")
	ok("claude_dir=: a bare flag is an error", d == nil and err ~= nil)
	d, err = state.check_claude_arg("/tmp/c")
	ok("claude_dir=: a folder is accepted, absent is nil without error", d == "/tmp/c" and err == nil and state.check_claude_arg(nil) == nil and select(2, state.check_claude_arg(nil)) == nil)
	-- the live map reads <claude_dir>/sessions/*.json, never *.key
	local cd = mktmp()
	sh("mkdir -p " .. cd .. "/sessions")
	write(cd .. "/sessions/4242.json", json.encode({ pid = 4242, sessionId = "S-CD", status = "idle", procStart = "Mon Dec 14 10:00:00 2026" }))
	write(cd .. "/sessions/4242.abc.key", "SECRET")
	local listed, readp = {}, {}
	local lres = live.read({
		claude_dir = cd,
		exec = function(argv)
			listed[#listed + 1] = table.concat(argv, " ")
			if argv[1] == "ls" then
				return { stdout = "4242.json\n4242.abc.key\n" }
			end
			return { stdout = "4242 Mon Dec 14 10:00:00 2026\n" }
		end,
		read_file = function(p)
			readp[#readp + 1] = p
			return sys.read_file(p)
		end,
	})
	ok("claude_dir=: live.read lists <dir>/sessions and reads only the .json", listed[1] == "ls -1 " .. cd .. "/sessions" and #readp == 1 and readp[1] == cd .. "/sessions/4242.json" and lres["S-CD"] and lres["S-CD"].state == "idle")
	sh("rm -rf " .. cd)
end

print(string.format("\n%d passed, %d failed", passed, failed))
os.exit(failed == 0 and 0 or 1)
