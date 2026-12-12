-- One per Rex server (init.lua starts it: `rex do --all watcher.lua`).
--  * opens/closes the per-tab sidebar when the toggle action asks
--  * follows each tab's focused non-sidebar pane -> cwd -> repo (focus.json)
--  * keeps the live-session map (live.json) and the transcript index
--    (index.json) current every 2 s
-- It never logs message contents; only counts and ids.

local dir = debug.getinfo(1, "S").source:match("^@?(.*/)") or "./"
local sys = dofile(dir .. "lib/sys.lua")
local json = dofile(dir .. "lib/json.lua")
local state = dofile(dir .. "lib/state.lua")
local toggle = dofile(dir .. "lib/toggle.lua")
local index_mod = dofile(dir .. "lib/index.lua")
local repo_mod = dofile(dir .. "lib/repo.lua")
local live_mod = dofile(dir .. "lib/live.lua")
local reconcile = dofile(dir .. "lib/reconcile.lua")

local terminal = "com.superlogical.terminal"
local client_label = "rex-session-tree"
local PANEL_LABEL = "Session Tree"
local SIDEBAR_COLS = 32
local rex_binary = sys.home
	.. "/Library/Application Support/com.superlogical.rex/RexServer/Versions/Current/Rex Server.app/Contents/MacOS/rex"
if not sys.read_file(rex_binary) then
	rex_binary = "rex"
end

local function check(value, err)
	if err ~= nil then
		error(err, 0)
	end
	return value
end

local function warn(msg)
	rex.log("warn", "rex-session-tree: " .. msg)
end

-- Single instance per server --------------------------------------------------
for _, c in ipairs(check(rex.call("client.list")).clients) do
	if c.info and c.info.label == client_label then
		rex.stop(0)
	end
end
check(rex.call("client.set_label", { label = client_label }))
state.ensure()

-- State ---------------------------------------------------------------------
local blocks = {} -- terminal block id -> { session_id, window_id, pids = set }
local panels = {} -- window id -> { block_id, session_id }
local last_work = {} -- window id -> block id
local cwd_of = {} -- block id -> cwd
local window_session = {} -- window id -> session id
local active_window = {} -- session id -> window id
local repos = repo_mod.new()
local idx = index_mod.new()
local focus_rev = 0
local attached = {} -- session id -> true once attach_and_scan succeeded

local function is_panel_label(label)
	return label == PANEL_LABEL
end

local function foreground_cwd(session_id, block_id)
	local r = rex.block.call(terminal, "process", { session_id = session_id, block_id = block_id })
	if not r then
		return nil
	end
	return r.foreground and r.foreground.cwd, r
end

local function note_pids(block_id, foreground, ancestors)
	local b = blocks[block_id]
	if not b then
		return
	end
	local set = {}
	if foreground and foreground.pid then
		set[foreground.pid] = true
	end
	for _, a in ipairs(ancestors or {}) do
		if a.pid then
			set[a.pid] = true
		end
	end
	b.pids = set
end

-- focus.json -----------------------------------------------------------------
local function write_focus()
	local windows = {}
	for wid, block_id in pairs(last_work) do
		local cwd = cwd_of[block_id]
		local key = cwd and repos:key(cwd) or nil
		windows[wid] = {
			session_id = window_session[wid],
			last_work_block = block_id,
			cwd = cwd,
			repo = key,
			repo_label = key and repo_mod.label(key) or nil,
			panel = panels[wid] and panels[wid].block_id or nil,
		}
	end
	local active = {}
	for sid, wid in pairs(active_window) do
		active[sid] = wid
	end
	state.write("focus.json", { windows = windows, active = active })
end

--- Re-reads one session's layout: sidebar blocks, the focused non-sidebar
--- block per window, and which windows lost all their work panes.
local function refresh_focus(session_id)
	local view, err = rex.call("session.view", { session_id = session_id })
	if err ~= nil or not view then
		return
	end
	active_window[session_id] = view.active_window_id
	local seen_windows = {}
	for _, w in ipairs(view.windows or {}) do
		local wid = w.window_id
		seen_windows[wid] = true
		window_session[wid] = session_id
		local labels, work_ids, panel_id = {}, {}, nil
		for _, layer in ipairs(w.layers or {}) do
			for _, b in ipairs(layer.blocks or {}) do
				labels[b.block_id] = b.label
				if b.creator_name == terminal then
					if is_panel_label(b.label) then
						panel_id = b.block_id
					else
						work_ids[#work_ids + 1] = b.block_id
						local rec = blocks[b.block_id]
						if not rec then
							rec = { session_id = session_id, window_id = wid, pids = {} }
							blocks[b.block_id] = rec
							local r = rex.block.call(terminal, "process", { session_id = session_id, block_id = b.block_id })
							if r then
								note_pids(b.block_id, r.foreground, r.ancestors)
							end
						end
						rec.window_id, rec.session_id = wid, session_id
					end
				end
			end
		end
		panels[wid] = panel_id and { block_id = panel_id, session_id = session_id } or nil
		local focused = w.focused_block_id
		local is_work = false
		for _, id in ipairs(work_ids) do
			is_work = is_work or id == focused
		end
		if is_work then
			last_work[wid] = focused
		elseif not (last_work[wid] and labels[last_work[wid]] ~= nil and not is_panel_label(labels[last_work[wid]])) then
			last_work[wid] = work_ids[1]
		end
		local lw = last_work[wid]
		if lw and not cwd_of[lw] then
			cwd_of[lw] = foreground_cwd(session_id, lw)
		end
		if panel_id and #work_ids == 0 then
			-- Only the sidebar is left in this tab.
			rex.call("block.close", { session_id = session_id, block_id = panel_id })
			panels[wid] = nil
		end
	end
	for wid, sid in pairs(window_session) do
		if sid == session_id and not seen_windows[wid] then
			window_session[wid], panels[wid], last_work[wid] = nil, nil, nil
		end
	end
	write_focus()
end

local pending = {}
local function refresh_soon(session_id)
	if pending[session_id] then
		return
	end
	pending[session_id] = true
	rex.after(0.1, function()
		pending[session_id] = nil
		refresh_focus(session_id)
	end)
end

-- Sidebar open/close ---------------------------------------------------------
local function resize(session_id, panel, anchor, ratio)
	local _, err = rex.call("session.resize_pane", {
		session_id = session_id,
		direction = "horizontal",
		before_block_id = panel,
		after_block_id = anchor,
		ratio = ratio,
	})
	if err ~= nil then
		warn("sizing the sidebar: " .. tostring(err))
	end
end

local function cols_of(session_id, block_id)
	local r = rex.block.call(terminal, "size", { session_id = session_id, block_id = block_id })
	return r and tonumber(r.columns)
end

local function clamp(x, lo, hi)
	return math.max(lo, math.min(hi, x))
end

local function open_panel(session_id, window_id, anchor)
	local anchor_cols = cols_of(session_id, anchor) or 160
	local result, err = rex.call("session.new_split", {
		session_id = session_id,
		anchor_id = anchor,
		direction = "horizontal",
		side = "before",
		focus = false,
		layout = {
			block = {
				flavor = terminal .. ".shell",
				label = PANEL_LABEL,
				options = {
					command = { rex_binary, "--autostart=false", "do", dir .. "panel.lua", "window=" .. window_id, "session=" .. session_id },
					shell = "none",
				},
			},
		},
	})
	if err ~= nil or not result then
		warn("opening the sidebar: " .. tostring(err))
		return
	end
	local panel = result.block_ids[1]
	panels[window_id] = { block_id = panel, session_id = session_id }
	-- ratio is the share the sidebar gets of the space it split off the anchor.
	resize(session_id, panel, anchor, clamp(SIDEBAR_COLS / anchor_cols, 0.1, 0.6))
	-- The app re-balances a new split once it renders it, so apply it again.
	rex.after(0.5, function()
		local pc, ac = cols_of(session_id, panel), cols_of(session_id, anchor)
		if pc and ac then
			resize(session_id, panel, anchor, clamp(SIDEBAR_COLS / (pc + ac), 0.1, 0.6))
		else
			resize(session_id, panel, anchor, clamp(SIDEBAR_COLS / anchor_cols, 0.1, 0.6))
		end
	end)
end

local function window_of(session_id, block_id)
	local listed = rex.call("session.list_blocks", { session_id = session_id })
	for _, b in ipairs(listed and listed.blocks or {}) do
		if b.block_id == block_id then
			return b.window_id
		end
	end
end

local function handle_toggle(req)
	local session_id, block_id = req.session_id, req.block_id
	if not session_id then
		return
	end
	check(rex.call("session.attach", { session_id = session_id }))
	local wid = block_id and window_of(session_id, block_id)
	if not wid then
		local view = rex.call("session.view", { session_id = session_id })
		wid = view and view.active_window_id
	end
	if not wid then
		warn("no window to toggle the sidebar in")
		return
	end
	refresh_focus(session_id)
	local p = panels[wid]
	if p then
		panels[wid] = nil
		local _, err = rex.call("block.close", { session_id = session_id, block_id = p.block_id })
		if err ~= nil then
			warn("closing the sidebar: " .. tostring(err))
		end
		write_focus()
		return
	end
	local anchor = last_work[wid]
	if not anchor then
		warn("no work pane in this tab to open the sidebar beside")
		return
	end
	open_panel(session_id, wid, anchor)
	rex.after(0.3, function()
		refresh_focus(session_id)
	end)
end

-- Index and live ticks ----------------------------------------------------------
local busy = false
local last_cache_save = 0
local live_dirty = true

local attach_and_scan -- defined below

--- Catches up on whatever the events missed: sessions the watcher is not
--- attached to (events only arrive for attached sessions) and blocks whose
--- window is still unknown (process_changed can see a pane before the layout).
local function reconcile_tick()
	local listed = rex.call("session.list")
	local known = {}
	for _, s in ipairs(listed and listed.sessions or {}) do
		known[s.session_id] = true
	end
	for sid in pairs(attached) do
		if not known[sid] then
			attached[sid] = nil
		end
	end
	for _, sid in ipairs(reconcile.unattached(listed and listed.sessions, attached)) do
		attach_and_scan(sid)
	end
	for _, sid in ipairs(reconcile.sessions_missing_windows(blocks)) do
		refresh_focus(sid)
	end
end

local function live_tick()
	local ok, err = pcall(reconcile_tick)
	if not ok then
		warn("reconcile: " .. tostring(err))
	end
	local map = live_mod.read({})
	live_mod.attach_blocks(map, blocks)
	state.write("live.json", { sessions = map })
end

local function index_tick(budget)
	local changed = idx:scan(budget)
	if not changed and not idx.pending then
		return
	end
	local sessions = idx:export()
	local map, labels = {}, {}
	local n = 0
	for _, s in pairs(sessions) do
		n = n + 1
		for cwd in pairs(s.cwds) do
			if not map[cwd] then
				local key = repos:key(cwd)
				map[cwd] = key
				labels[key] = repo_mod.label(key)
			end
		end
	end
	state.write("index.json", { sessions = sessions, repos = map, labels = labels })
	if os.time() - last_cache_save >= 10 or not idx.pending then
		last_cache_save = os.time()
		state.write("index-cache.json", idx:dump())
	end
end

local function tick()
	if busy then
		return
	end
	busy = true
	local ok, err = pcall(function()
		index_tick(40 * 1024 * 1024)
		live_tick()
	end)
	busy = false
	if not ok then
		warn("tick: " .. tostring(err))
	end
end

-- Startup -----------------------------------------------------------------------
do
	local cache = state.read("index-cache.json")
	if cache then
		idx:load(cache)
	end
end

function attach_and_scan(session_id)
	local _, err = rex.call("session.attach", { session_id = session_id })
	if err ~= nil then
		warn("attaching to a session: " .. tostring(err))
		return
	end
	attached[session_id] = true
	local listed = rex.call("session.list_blocks", { session_id = session_id })
	for _, b in ipairs(listed and listed.blocks or {}) do
		if b.creator_name == terminal and b.placement == "placed" and not is_panel_label(b.label) then
			blocks[b.block_id] = { session_id = session_id, window_id = b.window_id, pids = {} }
			local r = rex.block.call(terminal, "process", { session_id = session_id, block_id = b.block_id })
			if r then
				note_pids(b.block_id, r.foreground, r.ancestors)
				cwd_of[b.block_id] = r.foreground and r.foreground.cwd or cwd_of[b.block_id]
			end
		end
	end
	refresh_focus(session_id)
end

for _, s in ipairs(check(rex.call("session.list")).sessions) do
	attach_and_scan(s.session_id)
end

rex.every(0.5, function()
	if toggle.take_rescan() then
		idx = index_mod.new()
		repos = repo_mod.new()
		rex.after(0, tick)
	end
	local req = toggle.take()
	if req then
		local ok, err = pcall(handle_toggle, req)
		if not ok then
			warn("toggle: " .. tostring(err))
		end
	end
end)

rex.every(2, tick)
rex.after(0.05, tick)

-- Events ------------------------------------------------------------------------
rex.on("session_created", function(ctx, ev)
	local sid = reconcile.event_session_id(ev, ctx)
	if sid then
		attach_and_scan(sid)
	end
end)

rex.on("session_view_changed", function(ctx)
	if ctx.session_id then
		refresh_soon(ctx.session_id)
	end
end)

rex.on("active_window_changed", function(ctx)
	if ctx.session_id then
		refresh_soon(ctx.session_id)
	end
end)

rex.on("window_created", function(ctx)
	if ctx.session_id then
		refresh_soon(ctx.session_id)
	end
end)

rex.on("window_closed", function(ctx, ev)
	panels[ev.window_id], last_work[ev.window_id], window_session[ev.window_id] = nil, nil, nil
	write_focus()
end)

rex.on("terminal.process_changed", function(ctx, ev)
	local id = ctx.block_id
	if not blocks[id] and ctx.session_id then
		blocks[id] = { session_id = ctx.session_id, pids = {} }
	end
	note_pids(id, ev.foreground, ev.ancestors)
	if ev.foreground and ev.foreground.cwd then
		cwd_of[id] = ev.foreground.cwd
		local b = blocks[id]
		if b and b.window_id and last_work[b.window_id] == id then
			write_focus()
		end
	end
	-- A pane that just started claude shows up in live.json a moment later.
	rex.after(1, live_tick)
end)

rex.on("terminal.pwd_changed", function(ctx)
	local id = ctx.block_id
	local b = blocks[id]
	if not b then
		return
	end
	local cwd = foreground_cwd(b.session_id, id)
	if cwd and cwd ~= cwd_of[id] then
		cwd_of[id] = cwd
		if b.window_id and last_work[b.window_id] == id then
			write_focus()
		end
	end
end)

rex.on("block_closed", function(ctx, ev)
	local id = ev.block_id or ctx.block_id
	blocks[id], cwd_of[id] = nil, nil
	for wid, p in pairs(panels) do
		if p.block_id == id then
			panels[wid] = nil
		end
	end
	for wid, b in pairs(last_work) do
		if b == id then
			last_work[wid] = nil
		end
	end
	if ctx.session_id then
		refresh_soon(ctx.session_id)
	end
end)
