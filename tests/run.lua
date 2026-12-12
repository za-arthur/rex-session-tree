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
local tree = dofile(root .. "/lib/tree.lua")
local render = dofile(root .. "/lib/render.lua")
local live = dofile(root .. "/lib/live.lua")
local repo = dofile(root .. "/lib/repo.lua")
local switch = dofile(root .. "/lib/switch.lua")
local guard = dofile(root .. "/lib/guard.lua")
local reconcile = dofile(root .. "/lib/reconcile.lua")
local nav = dofile(root .. "/lib/nav.lua")
local info = dofile(root .. "/lib/info.lua")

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
	-- reconcile (watcher) ---------------------------------------------------
	ok("reconcile: session_created payload shape", reconcile.event_session_id({ session = { session_id = "S1" } }, {}) == "S1")
	ok("reconcile: session_created flat shape", reconcile.event_session_id({ session_id = "S2" }, {}) == "S2")
	ok("reconcile: session_created falls back to ctx", reconcile.event_session_id({}, { session_id = "S3" }) == "S3")
	ok("reconcile: nothing -> nil", reconcile.event_session_id(nil, nil) == nil)
	local un = reconcile.unattached({ { session_id = "A" }, { session_id = "B" }, { session_id = "C" } }, { B = true })
	ok("reconcile: unattached sessions", #un == 2 and un[1] == "A" and un[2] == "C")
	local miss = reconcile.sessions_missing_windows({ b1 = { session_id = "S", window_id = "W" }, b2 = { session_id = "T" }, b3 = { session_id = "T" }, b4 = { pids = {} } })
	ok("reconcile: sessions with window-less blocks", #miss == 1 and miss[1] == "T")
	ok("clear keys: ctrl-e, 20x ctrl-k, 20x ctrl-u, no esc", switch._clear_keys():sub(1, 1) == "\5" and #switch._clear_keys() == 41 and not switch._clear_keys():find("\27", 1, true))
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

print(string.format("\n%d passed, %d failed", passed, failed))
os.exit(failed == 0 and 0 or 1)
