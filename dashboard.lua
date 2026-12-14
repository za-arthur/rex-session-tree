-- The dashboard. Runs as `rex do dashboard.lua session=<id> window=<id>
-- origin=<block>` in the float the action rex_session_tree_dashboard opened.
-- It reads the repo of the origin pane, scans the transcripts of that repo's
-- project folders itself (cached per folder: manifest.json plus
-- projects/<slug>.json, lib/cache.lua; a parent in another folder is loaded
-- lazily through the manifest), and builds the live map from ~/.claude/sessions plus the panes of all sessions.
-- Keys: Enter/o/f act; q / Esc close (Esc clears a filter first).
-- It floats at first. The user may dock it into the tiled layout (Rex move
-- shortcuts); it notices through session_view_changed (dash.placement):
--   * floating: Enter/o/f close it after success; the origin pane stays fixed;
--   * tiled: it stays open after Enter/o/f (focus goes to the target pane) and
--     follows the focused pane of its window: that pane's repo becomes the
--     scope and the pane the origin (the "last work block" for in-place resume).
-- It never logs transcript contents.
--
-- Nothing here waits for an external command. The script is driven by one
-- rex.every timer (a sleep loop would stop Rex from delivering command output,
-- timers and events): each turn reads the keys, draws, then spends a few
-- milliseconds on background work: starting/polling commands (lib/jobs.lua),
-- folding their output line by line, small tasks, and rebuilding what changed.
-- Optional: claude_dir=<dir> (default ~/.claude); debug=1 (and state=<dir> for a private state dir) writes timings
-- to <state dir>/dashboard-debug.log (lib/prof.lua).

local dir = debug.getinfo(1, "S").source:match("^@?(.*/)") or "./"
local sys = dofile(dir .. "lib/sys.lua")
local state = dofile(dir .. "lib/state.lua")
do
	-- An empty state= is an error: it must never fall back to the real state dir.
	local sdir, serr = state.check_arg(rex.args.state)
	if serr then
		io.stderr:write(serr .. "\n")
		error(serr, 0)
	end
	if sdir then
		os.setenv("RST_STATE_DIR", sdir)
	end
end
-- Optional claude_dir=<dir> replaces ~/.claude (transcripts and live sessions).
local CLAUDE_DIR
do
	local cdir, cerr = state.check_claude_arg(rex.args.claude_dir)
	if cerr then
		io.stderr:write(cerr .. "\n")
		error(cerr, 0)
	end
	CLAUDE_DIR = cdir
end
local tree_mod = dofile(dir .. "lib/tree.lua")
local switch = dofile(dir .. "lib/switch.lua")
local repo_mod = dofile(dir .. "lib/repo.lua")
local index_mod = dofile(dir .. "lib/index.lua")
local cache_mod = dofile(dir .. "lib/cache.lua")
local live_mod = dofile(dir .. "lib/live.lua")
local nav = dofile(dir .. "lib/nav.lua")
local tui = dofile(dir .. "lib/tui.lua")
local mouse = dofile(dir .. "lib/mouse.lua")
local folds_mod = dofile(dir .. "lib/folds.lua")
local dash = dofile(dir .. "lib/dash.lua")
local reconcile = dofile(dir .. "lib/reconcile.lua")
local prof = dofile(dir .. "lib/prof.lua")
local sched = dofile(dir .. "lib/sched.lua")
local jobs_mod = dofile(dir .. "lib/jobs.lua")
local async = dofile(dir .. "lib/async.lua")
local livemap_mod = dofile(dir .. "lib/livemap.lua")
local livefeed_mod = dofile(dir .. "lib/livefeed.lua")

state.ensure()
prof.init(rex.args.debug ~= nil, state.path("dashboard-debug.log"))

local terminal = tui.terminal
local session_id = rex.args.session or rex.session_id
local window_arg = rex.args.window
local origin = rex.args.origin
local block_id = rex.block_id or os.getenv("REX_BLOCK")
local clock = os.clock -- wall-clock seconds under Rex

local UTC_OFFSET = tui.utc_offset_min()
local TICK = 0.02 -- seconds between turns
local BG_BUDGET = 0.006 -- seconds of background work per turn
local REFRESH = 2 -- seconds between live-map / index / branch refreshes
local RECONCILE = 10 -- seconds between checks that all sessions are attached
local SAVE_EVERY = 30 -- seconds between cache saves (and one at close)

local P = {
	cols = 100,
	rows_h = 30,
	folds = {},
	selected_key = nil,
	sel = 1,
	scroll = 0,
	status = nil,
	status_err = false,
	status_until = 0,
	sessions = {},
	live = {},
	tree = nil,
	repo = nil,
	branch = nil,
	rows = {},
	rows_dirty = true,
	filter = "",
	filtering = false,
	show_info = nil,
	show_help = false,
	scanning = true,
	dirty = true,
}

local function now()
	return os.time()
end

local function set_status(msg, is_err)
	P.status, P.status_err, P.status_until = msg, is_err, now() + 5
	P.dirty = true
end

-- Machinery ---------------------------------------------------------------------------
local jobs = jobs_mod.new({
	spawn = async.spawn,
	limits = { jq = 2, git = 2, find = 1, ps = 1, ls = 1 },
	default_limit = 1,
	clock = clock,
	on_slow = function(job, what, ms)
		prof.note(string.format("slow %s %s %.1fms", job.kind, what, ms))
	end,
	on_finish = function(job, ms, res)
		prof.add("job." .. job.kind, ms)
		if prof.enabled and not res.ok then
			prof.note("job " .. job.kind .. " not ok: code=" .. tostring(res.code) .. " killed=" .. tostring(res.killed) .. " err=" .. tostring(res.err))
		end
	end,
})
local tasks = sched.queue(function(msg)
	set_status("task: " .. msg, true)
end)
local quiet = sched.quiet(clock, 0.3) -- heavy units (the cache save) wait for 300 ms without keys
local save_deb = sched.debounce(clock, SAVE_EVERY)
save_deb.last = clock() -- the first save comes SAVE_EVERY after the start (or when the first full scan is done)
local idx_gen, repos_gen = sched.gen(), sched.gen()

local idx = index_mod.new({ claude_dir = CLAUDE_DIR })
local cache = cache_mod.new(state.default, { claude_dir = idx.claude_dir })
local repos = repo_mod.new()
local folds = folds_mod.new(state.default) -- fold state per repo (folds.json)
local repos_dirty = false -- repos.json needs a write
local slugs, slug_set = {}, {} -- project folders of the repo (scanned), as list and set
local scope_id = 0 -- bumped whenever the set of folders is chosen again
local discovered_for = -1
local save_items, save_pos = nil, 1 -- a save in progress (cache:plan_save items)
local lm = livemap_mod.new()
local feed = livefeed_mod.new({ jobs = jobs, claude_dir = CLAUDE_DIR })
local live_raw = {} -- sessionId -> live entry, from the sessions files
local live_sig, lm_seen = "", -1
local stage = "init" -- init -> boot -> loading -> prefer -> idle
local scan_now, scan_epoch = false, 0
local attached = {} -- Rex session id -> true
local view_pending = {}
local last_refresh, last_reconcile = -math.huge, clock()
local branch_busy = false
local place -- last known placement of this block (dash.placement)
local origin_seq = 0 -- bumped whenever the origin changes; late answers for an older one are dropped
local check_placement, adopt_origin
local last_age_mark = 0
local first_scan_saved = false
local first_tree = false
local cold_start = false -- no cache yet: save as soon as the first scan is done
local lazy_busy = 0 -- single transcripts being read for a parent in another folder

-- Origin pane --------------------------------------------------------------------
local function origin_cwd(blk)
	local ok, r = pcall(rex.block.call, terminal, "process", { session_id = session_id, block_id = blk })
	local cwd = ok and r and r.foreground and r.foreground.cwd
	if not cwd or cwd == "" then
		local ok2, p = pcall(rex.block.call, terminal, "pwd", { session_id = session_id, block_id = blk })
		cwd = ok2 and type(p) == "table" and dash.pwd_path(p.pwd) or nil
	end
	return cwd
end

-- Live map ---------------------------------------------------------------------------
--- Joins the sessions files with the blocks (by pid). Marks the rows stale only
--- when something visible changed.
local function apply_live()
	local copy = {}
	for id, l in pairs(live_raw) do
		local c = {}
		for k, v in pairs(l) do
			c[k] = v
		end
		copy[id] = c
	end
	live_mod.attach_blocks(copy, lm.blocks)
	local keys = {}
	for id, l in pairs(copy) do
		keys[#keys + 1] = id .. ":" .. tostring(l.state) .. ":" .. tostring(l.block_id) .. ":" .. tostring(l.activity)
	end
	table.sort(keys)
	local sig = table.concat(keys, "|")
	P.live = copy
	lm_seen = lm.gen
	if sig ~= live_sig then
		live_sig = sig
		P.rows_dirty, P.dirty = true, true
	end
end

--- Where the dashboard's own block sits now, from a session.view snapshot: floating
--- or tiled, its window, its session (Rex may move the block). A docked dashboard
--- follows the focused pane of its window.
function check_placement(view, sid)
	local p = dash.placement(view, block_id)
	if not p then
		return
	end
	place = p
	session_id = sid
	window_arg = p.window_id
	local nb = dash.follow_origin(p, block_id, origin)
	if nb then
		adopt_origin(nb)
	end
end

--- Reads one session's layout (a task of its own, then one task per new block
--- for its pids), so no single unit of work is long.
local function read_layout(sid)
	tasks:push(function()
		local view, err = rex.call("session.view", { session_id = sid })
		if err ~= nil or not view then
			return
		end
		check_placement(view, sid)
		local need = lm:set_session(sid, dash.terminal_blocks(view, sid))
		for _, bid in ipairs(need) do
			tasks:push(function()
				local ok, r = pcall(rex.block.call, terminal, "process", { session_id = sid, block_id = bid })
				if ok and type(r) == "table" then
					lm:on_process(bid, sid, r.foreground, r.ancestors)
				end
			end)
		end
	end)
end

local function attach_session(sid)
	tasks:push(function()
		local _, aerr = rex.call("session.attach", { session_id = sid })
		if aerr ~= nil then
			return
		end
		attached[sid] = true
		read_layout(sid)
	end)
end

--- Re-reads one session's layout a moment after an event, once per burst.
local function view_soon(sid)
	if not sid or view_pending[sid] then
		return
	end
	view_pending[sid] = true
	-- our own session: quick, so that following the focus feels immediate
	rex.after(sid == session_id and 0.05 or 0.3, function()
		view_pending[sid] = nil
		if not attached[sid] then
			return
		end
		read_layout(sid)
	end)
end

--- Attaches to sessions not attached yet and forgets the closed ones (events
--- only arrive for attached sessions); re-reads the layout of sessions with a
--- block that has no window yet.
local function reconcile_sessions()
	view_soon(session_id) -- safety net for a missed view event (docking, focus)
	local listed = rex.call("session.list")
	local known = {}
	for _, s in ipairs(listed and listed.sessions or {}) do
		known[s.session_id] = true
	end
	for sid in pairs(attached) do
		if not known[sid] then
			attached[sid] = nil
			lm:drop_session(sid)
		end
	end
	for _, sid in ipairs(reconcile.unattached(listed and listed.sessions, attached)) do
		attach_session(sid)
	end
	for _, sid in ipairs(lm:missing_windows()) do
		view_soon(sid)
	end
end

-- Index and tree --------------------------------------------------------------------
local function repo_of(cwd)
	return repos:peek(cwd)
end

local function on_resolved()
	repos_gen:bump()
	repos_dirty = true
	save_deb:mark()
end

--- A fork parent / continued-in target in a folder outside the repo's own:
--- the manifest says which folder; its shard is loaded (a task), and when that
--- has no entry for it, just that transcript is read.
local function resolve_ref(w)
	tasks:push(function()
		if not idx.loaded[w.slug] then
			cache:load_shard(idx, w.slug)
			idx_gen:bump()
		end
		local path = idx.claude_dir .. "/projects/" .. w.slug .. "/" .. w.id .. ".jsonl"
		if idx.files[path] then
			return
		end
		lazy_busy = lazy_busy + 1
		idx:scan_async(jobs, {
			slugs = { w.slug },
			filter = function(p)
				return p == path
			end,
			queue = tasks,
			on_change = function()
				idx_gen:bump()
				save_deb:mark()
			end,
		}, function()
			lazy_busy = lazy_busy - 1
		end)
	end)
end

--- Rebuilds sessions and the tree from the index; asks git (in the background)
--- about cwds not resolved yet, those of the repo's own project folders first.
--- Until answered a cwd counts as outside the repo.
local function rebuild_tree()
	local t0 = prof.start()
	P.sessions = idx:export()
	P.tree = P.repo and tree_mod.build(P.sessions, repo_of, P.repo) or nil
	for path, e in pairs(idx.files) do
		for cwd in pairs(e.s.cwds) do
			if not repos:peek(cwd) then
				repos:resolve_async(jobs, cwd, { front = slug_set[index_mod.slug_of(path)] or false }, on_resolved)
			end
		end
	end
	for _, w in ipairs(cache:wanted(P.sessions)) do
		if not slug_set[w.slug] then -- the folders of the repo are scanned anyway
			cache.tried_refs[w.id] = true
			resolve_ref(w)
		end
	end
	P.rows_dirty, P.dirty = true, true
	prof.stop("rebuild", t0)
	if prof.enabled and not first_tree and P.tree and P.tree.count > 0 then
		first_tree = true
		prof.note("first tree with sessions")
	end
end
local tree_d = sched.derived({ idx_gen, repos_gen }, rebuild_tree, clock, 0.15)

local bg_start = 0
local function has_time()
	return clock() - bg_start < BG_BUDGET
end

--- Writes what changed: one file per call (all of them when force), so no
--- turn is long. Only changed shards, the manifest when it changed, and
--- repos.json when a cwd was resolved. Atomic writes (temp + rename); another
--- dashboard writes only its own shards, the manifest is merged on write.
local function do_save(force)
	if not save_items then
		if not save_deb:due(force) then
			return
		end
		save_items = cache:plan_save(idx, repo_of)
		if repos_dirty then
			save_items[#save_items + 1] = {
				name = "repos",
				fn = function()
					local _, n = state.write("repos.json", repos.cache, { fast = true })
					repos_dirty = false
					return n or 0
				end,
			}
		end
		if folds:dirty() then
			save_items[#save_items + 1] = {
				name = "folds",
				fn = function()
					-- prune only against a complete tree
					local live = {}
					if P.repo and P.tree and P.tree.count > 0 and not P.scanning then
						live[P.repo] = folds_mod.live_keys(P.tree)
					end
					return folds:save(live)
				end,
			}
		end
		save_pos = 1
		save_deb.t0, save_deb.bytes = prof.start(), 0
	end
	while save_pos <= #save_items do
		local it = save_items[save_pos]
		save_pos = save_pos + 1
		local t0 = prof.start()
		local n = it.fn() or 0
		save_deb.bytes = save_deb.bytes + n
		prof.stop("save." .. it.name, t0)
		if not force and not has_time() then
			break
		end
	end
	if save_pos > #save_items then
		save_items = nil
		save_deb:done()
		prof.note(string.format("save_cache done bytes=%d", save_deb.bytes))
	end
end

local function start_scan(which)
	if scan_now then
		return
	end
	scan_now = true
	local epoch = scan_epoch
	local my_scope = scope_id
	local t0 = prof.start()
	idx:scan_async(jobs, {
		slugs = slugs,
		parallel = 2,
		queue = tasks,
		on_change = function()
			idx_gen:bump()
			save_deb:mark()
		end,
	}, function(_, ok)
		if epoch ~= scan_epoch then
			return
		end
		scan_now = false
		prof.stop("scan." .. which, t0)
		if ok and which == "prefer" and my_scope == scope_id then
			stage = "idle"
		end
	end)
end

--- Folders the manifest does not know yet: a listing of projects/ (once per
--- choice of folders). Those whose name could belong to the repo join the
--- scanned folders; the others only get their session ids registered in the
--- manifest (file names, nothing is read), so a parent there resolves later.
local function discover()
	if discovered_for == scope_id then
		return
	end
	discovered_for = scope_id
	local my_scope = scope_id
	local names = {}
	jobs:submit({
		kind = "ls",
		argv = { "ls", "-1", idx.claude_dir .. "/projects" },
		timeout = 10,
		on_line = function(line)
			names[#names + 1] = line
		end,
		on_done = function(res)
			if not res.ok or my_scope ~= scope_id then
				return
			end
			local known = {}
			for _, n in ipairs(cache:slug_names()) do
				known[n] = true
			end
			local unknown = {}
			for _, n in ipairs(names) do
				if not known[n] and not slug_set[n] then
					unknown[#unknown + 1] = n
				end
			end
			if #unknown == 0 then
				return
			end
			local mine = dash.repo_slugs(P.repo, P.origin_cwd, unknown, function()
				return {}
			end)
			local is_mine = {}
			for _, n in ipairs(mine) do
				is_mine[n] = true
				slugs[#slugs + 1] = n
				slug_set[n] = true
			end
			if #mine > 0 then
				last_refresh = -math.huge -- scan them at once
			end
			local others = {}
			for _, n in ipairs(unknown) do
				if not is_mine[n] then
					others[#others + 1] = n
				end
			end
			if #others == 0 then
				return
			end
			idx:list_slugs_async(jobs, others, function(found)
				if not found then
					return
				end
				for _, n in ipairs(others) do
					cache:note_sessions(n, found[n] or {})
				end
				save_deb:mark()
			end)
		end,
	})
end

--- After the repo of the origin pane is known: choose its project folders
--- (the manifest's, plus those whose name fits), load their shards (one task
--- each), then scan only those folders.
local function begin_scans(cwd)
	scope_id = scope_id + 1
	slugs = dash.repo_slugs(P.repo, cwd, cache:slug_names(), function(n)
		return cache:slug_repos(n)
	end)
	slug_set = {}
	for _, n in ipairs(slugs) do
		slug_set[n] = true
	end
	stage = "loading"
	local my_scope = scope_id
	local pending = #slugs
	local t0 = prof.start()
	local function finished()
		prof.stop("shards.load", t0)
		prof.note(string.format("shards loaded: %d bytes, %d shards", cache.read_bytes, cache.read_shards))
		idx_gen:bump() -- shows what the cache has
		if my_scope == scope_id then
			stage = "prefer"
		end
	end
	if pending == 0 then
		return finished()
	end
	for _, n in ipairs(slugs) do
		tasks:push(function()
			if my_scope == scope_id then
				cache:load_shard(idx, n)
			end
			pending = pending - 1
			if pending == 0 then
				finished()
			end
		end)
	end
end

local function refresh_branch()
	if not P.origin_cwd or branch_busy then
		return
	end
	branch_busy = true
	local cwd = P.origin_cwd
	repo_mod.branch_async(jobs, cwd, function(b)
		branch_busy = false
		if cwd ~= P.origin_cwd then
			return refresh_branch()
		end
		if b ~= P.branch then
			P.branch = b
			P.dirty = true
		end
	end)
end

--- Makes `blk` the origin pane: its cwd gives the repo (asynchronously), which
--- re-scopes the tree when it differs. Used at start and, docked, when focus moves.
function adopt_origin(blk)
	origin = blk
	origin_seq = origin_seq + 1
	local seq = origin_seq
	local cwd = origin_cwd(blk)
	local booting = stage == "boot" or stage == "booting"
	if not cwd then
		if booting then
			begin_scans(nil)
		end
		return
	end
	P.origin_cwd = cwd
	if booting then
		stage = "boot"
	end
	repos:resolve_async(jobs, cwd, { front = true }, function(key)
		if seq ~= origin_seq then
			return
		end
		local changed = key ~= P.repo
		P.repo = key
		if changed or stage == "boot" then
			P.folds = key and folds:get(key) or {}
			P.rows_dirty = true
		end
		if stage == "boot" then
			begin_scans(cwd)
		elseif changed then
			P.tree, P.selected_key, P.sel, P.scroll = nil, nil, 1, 0
			P.rows_dirty = true
			begin_scans(cwd)
		end
		if changed then
			P.branch = nil
		end
		P.dirty = true
		refresh_branch()
	end)
end

local function boot()
	state.ensure()
	state.ensure("projects")
	-- Known cwd -> repo answers from the last run.
	local rj, rtext = state.read("repos.json")
	repos:seed(rj)
	folds:load()
	local t0 = prof.start()
	local how = cache:migrate(function(cwd)
		return repos:peek(cwd)
	end)
	if how then
		prof.stop("migrate." .. how, t0)
	end
	cold_start = not cache:load_manifest()
	prof.note(string.format("start read: manifest %d bytes, repos.json %d bytes", cache.read_bytes, rtext and #rtext or 0))
	for _, s in ipairs((rex.call("session.list") or {}).sessions or {}) do
		attach_session(s.session_id)
	end
	adopt_origin(origin)
	view_soon(session_id) -- learn whether we start floating or docked
end

-- Background work ---------------------------------------------------------------------
local function refresh()
	last_refresh = clock()
	feed:cycle(function(map)
		live_raw = map
		apply_live()
	end)
	if stage == "idle" and not scan_now then
		start_scan("idle")
		discover()
	end
	refresh_branch()
	-- relative ages in the rows move with the clock
	if now() - last_age_mark >= 5 then
		last_age_mark = now()
		P.rows_dirty, P.dirty = true, true
	end
end

local function background()
	bg_start = clock()
	local t = prof.start()
	local function lap(name)
		if prof.enabled then
			local n = clock()
			prof.add("bg." .. name, (n - t) * 1000)
			t = n
		end
	end
	if stage == "init" then
		stage = "booting"
		boot()
		lap("boot")
	end
	jobs:tick()
	lap("jobs_tick")
	jobs:drain(has_time)
	lap("drain")
	if jobs.last_error then
		set_status("job: " .. jobs.last_error, true)
		jobs.last_error = nil
	end
	tasks:run(has_time)
	lap("tasks")
	if lm.gen ~= lm_seen then
		apply_live()
		lap("apply_live")
	end
	if stage == "prefer" and not scan_now then
		start_scan(stage)
		lap("start_scan")
	end
	if clock() - last_refresh >= REFRESH and stage ~= "booting" and stage ~= "boot" then
		refresh()
		lap("refresh")
	end
	if clock() - last_reconcile >= RECONCILE then
		last_reconcile = clock()
		pcall(reconcile_sessions)
		lap("reconcile")
	end
	if has_time() then
		tree_d:update()
		lap("tree")
	end
	if has_time() and quiet:is_quiet() then
		do_save(false)
	end
	local scanning = stage ~= "idle" or scan_now or lazy_busy > 0 or repos:resolving() > 0 or jobs:busy("jq") > 0
	if scanning ~= P.scanning then
		P.scanning = scanning
		P.dirty = true
		if not scanning then
			prof.note("scan done (full tree)")
		end
		if not scanning and not first_scan_saved then
			first_scan_saved = true
			if cold_start then
				save_deb:mark()
				save_deb.last = -math.huge
			end
		end
	end
end

-- Drawing -----------------------------------------------------------------------------
local function draw()
	local t0 = prof.start()
	if prof.enabled then
		local t1 = clock()
		tui.ensure_rows(P, now(), UTC_OFFSET)
		prof.add("rows", (clock() - t1) * 1000)
	else
		tui.ensure_rows(P, now(), UTC_OFFSET)
	end
	local r = P.rows[P.sel]
	local node = r and r.node
	local lay = dash.layout(P.cols)
	local f = dash.frame({
		cols = P.cols,
		rows = P.rows_h,
		color = true,
		header = dash.header({
			waiting = stage == "init" or stage == "booting",
			repo = P.repo,
			label = P.repo and repo_mod.label(P.repo),
			branch = P.branch,
			count = P.tree and P.tree.count or 0,
			filter = P.filter,
			scanning = P.scanning,
		}),
		footer = dash.footer({
			filtering = P.filtering,
			filter = P.filter,
			status = (P.status and now() < P.status_until) and P.status or nil,
			status_err = P.status_err,
		}, lay.width),
		rows_r = P.rows,
		sel = P.sel,
		scroll = P.scroll,
		node = node,
		state = node and P.live[node.id] and P.live[node.id].state,
		utc_offset = UTC_OFFSET,
		show_info = P.show_info,
		show_help = P.show_help,
	})
	P.scroll = f.scroll
	P.geo, P.geo_rows = f.geo, P.rows
	local out = { "\27[?2026h" }
	for i, line in ipairs(f.lines) do
		out[#out + 1] = string.format("\27[%d;1H%s\27[K", i, line)
	end
	for i = #f.lines + 1, P.rows_h do
		out[#out + 1] = string.format("\27[%d;1H\27[K", i)
	end
	out[#out + 1] = "\27[?2026l"
	io.write(table.concat(out))
	io.flush()
	prof.stop("render", t0)
end

-- Closing ------------------------------------------------------------------------------
--- Kills every command still running and saves the cache (once more).
local function shutdown()
	scan_epoch = scan_epoch + 1
	jobs:kill_all()
	if folds:dirty() then
		save_deb:mark()
	end
	pcall(do_save, true)
	prof.note("shutdown")
end

local function close_dashboard()
	tui.leave()
	shutdown()
	rex.call("block.close", { session_id = session_id, block_id = block_id })
	rex.sleep(0.5)
	rex.stop(0)
end

--- Where this block sits right now (fresh session.view; the last known place when
--- that fails).
local function current_place()
	local view, err = rex.call("session.view", { session_id = session_id })
	if err == nil and view then
		local p = dash.placement(view, block_id)
		if p then
			place, window_arg = p, p.window_id
		end
	end
	return place
end

--- After a successful action: put focus on the target pane. A floating dashboard
--- then closes (and focuses again, since closing may hand focus back to the pane
--- under it); a docked one stays open, focus on the target. An error stays open
--- with its message.
local function finish(msg, is_err, block, rex_session)
	local d = dash.after_action(msg, is_err, block, rex_session, current_place())
	if d.err then
		return set_status(d.message, true)
	end
	if not d.close then
		if d.focus_block then
			rex.call("session.focus_block", { session_id = d.focus_session or session_id, block_id = d.focus_block })
		end
		return set_status(d.message, false)
	end
	if d.focus_block then
		rex.call("session.focus_block", { session_id = d.focus_session or session_id, block_id = d.focus_block })
	end
	tui.leave()
	shutdown()
	rex.call("block.close", { session_id = session_id, block_id = block_id })
	if d.focus_block then
		rex.call("session.focus_block", { session_id = d.focus_session or session_id, block_id = d.focus_block })
	end
	rex.sleep(0.5)
	rex.stop(0)
end

-- Actions -------------------------------------------------------------------------------
local function toggle_fold()
	if nav.toggle(P.rows, P.sel, P.folds) then
		P.rows_dirty, P.dirty = true, true
	end
end

local function target_session(r)
	if not r or not r.id then
		set_status("select a session", true)
		return nil
	end
	local s = P.sessions[r.id]
	if not s then
		set_status("unknown session", true)
		return nil
	end
	return s
end

--- Switch context: the origin pane plays the part of the last work block (a docked dashboard: the followed pane).
local function make_ctx()
	local ws = dash.window_state(origin, lm.blocks, window_arg)
	return { session_id = session_id, window_id = ws.window_id, anchor = ws.last_work_block }
end

local function open_selected(force_split)
	local r = P.rows[P.sel]
	if not r then
		return
	end
	if r.kind == "group" or r.kind == "agents" or r.kind == "earlier" then
		return toggle_fold()
	end
	local s = target_session(r)
	if not s then
		return
	end
	-- The guards run inside switch.activate, right before the keys are typed.
	local ok, msg, is_err, block, rex_session = pcall(switch.activate, make_ctx(), s, P.live, { split = force_split })
	if not ok then
		return set_status("switch failed: " .. tostring(msg), true)
	end
	if r.kind == "branch" and not is_err then
		msg = tostring(msg) .. " - use /rewind (Esc Esc) to pick this branch"
	end
	finish(msg, is_err, block, rex_session)
end

local function fork_selected()
	local r = P.rows[P.sel]
	if r and (r.kind == "group" or r.kind == "agents" or r.kind == "earlier") then
		return set_status("select a session to fork", true)
	end
	local s = target_session(r)
	if not s then
		return
	end
	local ok, msg, is_err, block = pcall(switch.fork, make_ctx(), s)
	if not ok then
		return set_status("fork failed: " .. tostring(msg), true)
	end
	finish(msg, is_err, block, session_id)
end

local function key(k)
	if tui.common_key(P, k) then
		return
	end
	if k == "esc" or k == "q" then
		close_dashboard()
	elseif k == "\r" or k == "\n" then
		open_selected()
	elseif k == "o" then
		open_selected(true)
	elseif k == "f" then
		fork_selected()
	elseif k == "p" then
		P.show_info = dash.toggle_info(dash.layout(P.cols).wide, P.show_info)
		P.show_help = false
	elseif k == "?" then
		P.show_help = not P.show_help
	elseif k == "r" then
		-- Start over: a scan still running finishes into the old index, unseen.
		scan_epoch = scan_epoch + 1
		scan_now = false
		first_scan_saved = false
		idx = index_mod.new({ claude_dir = CLAUDE_DIR })
		cache = cache_mod.new(state.default, { claude_dir = idx.claude_dir })
		repos = repo_mod.new()
		slugs, slug_set, save_items = {}, {}, nil
		scope_id = scope_id + 1
		P.tree, P.sessions = nil, {}
		stage = "init"
		set_status("rescanning...", false)
	end
end

--- A mouse report (lib/mouse.lua decides). Uses the geometry of the last frame;
--- ignored while the rows are stale (a fold or rebuild waits for the next frame).
local function on_mouse(ev)
	if not P.geo or P.geo_rows ~= P.rows or P.rows_dirty then
		return
	end
	local a
	a, P.last_click = mouse.decide(ev, P.geo, P.rows, P.sel, P.last_click, clock(), { filtering = P.filtering })
	if not a then
		return
	end
	P.dirty = true
	if a.act == "scroll" then
		tui.wheel(P, a.delta)
		return
	end
	tui.select_row(P, a.row)
	if a.act == "fold" then
		toggle_fold()
	elseif a.act == "open" then
		open_selected()
	end
end

-- Events -------------------------------------------------------------------------------
-- Handlers only update tables (the layout is re-read in a task). Events arrive
-- for attached sessions only, which attach_session / reconcile_sessions ensure.
local function safe(fn, name)
	return function(ctx, ev)
		if prof.enabled then
			prof.note("event " .. name)
		end
		local ok, err = pcall(fn, ctx or {}, ev or {})
		if not ok then
			prof.note("event error: " .. tostring(err))
		end
	end
end

rex.on("terminal.process_changed", safe(function(ctx, ev)
	if ctx.block_id == block_id or not ctx.block_id then
		return
	end
	local r = lm:on_process(ctx.block_id, ctx.session_id, ev.foreground, ev.ancestors)
	if r == "unknown" then
		view_soon(ctx.session_id)
	end
end, "process_changed"))

rex.on("block_closed", safe(function(ctx, ev)
	local id = ev.block_id or ctx.block_id
	if id == block_id then
		tui.mouse_off() -- closed from outside: leave no mouse mode behind
	end
	if id then
		lm:on_closed(id)
	end
end, "block_closed"))

rex.on("session_created", safe(function(ctx, ev)
	local sid = reconcile.event_session_id(ev, ctx)
	if sid and not attached[sid] then
		attach_session(sid)
	end
end, "session_created"))

rex.on("session_view_changed", safe(function(ctx)
	view_soon(ctx.session_id)
end, "session_view_changed"))

-- Main loop ------------------------------------------------------------------------------
tui.enter()
tui.sync_size(P, session_id, block_id)

local last_tick, last_size = nil, clock()
local function turn()
	local t0 = clock()
	if last_tick then
		prof.gap((t0 - last_tick) * 1000)
	end
	last_tick = t0
	local nkeys = tui.poll_keys(key, function(msg)
		set_status(msg, true)
	end, on_mouse)
	if nkeys > 0 and folds:dirty() then
		save_deb:mark()
	end
	if nkeys > 0 then
		quiet:touch()
		P.dirty = true
	end
	if clock() - last_size >= 1 then
		last_size = clock()
		tui.sync_size(P, session_id, block_id)
	end
	if P.dirty then
		P.dirty = false
		local dok, derr = pcall(draw)
		if not dok then
			io.write("\27[H\27[2J" .. tostring(derr))
		end
		if nkeys > 0 then
			prof.key((clock() - t0) * 1000)
		end
	end
	local t1 = clock()
	local bok, berr = pcall(background)
	if not bok then
		set_status("background: " .. tostring(berr), true)
	end
	prof.add("background", (clock() - t1) * 1000)
	if P.dirty then
		P.dirty = false
		pcall(draw)
	end
end

local function first_draw()
	local ok, err = pcall(draw)
	if not ok then
		io.write("\27[H\27[2J" .. tostring(err))
	end
end
first_draw()
rex.every(TICK, turn)
