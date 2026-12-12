-- The sidebar TUI. Runs as `rex do panel.lua window=<id> session=<id>` in the
-- sidebar pane the watcher opened. It only reads focus.json / live.json /
-- index.json from the state dir (polled every 250 ms) and builds the tree for
-- the repo of the tab's focused work pane.
-- Keys: j/k or arrows move, g/G top/bottom, Enter switches (or folds a group;
-- resumes in an idle Claude pane when safe), o always opens a split, f forks the
-- session in a split, h/l fold, p info box, / filter, ? help, r rescans, q hides
-- the sidebar. Folds, filter and boxes live in memory only.

local dir = debug.getinfo(1, "S").source:match("^@?(.*/)") or "./"
local sys = dofile(dir .. "lib/sys.lua")
local json = dofile(dir .. "lib/json.lua")
local state = dofile(dir .. "lib/state.lua")
local toggle = dofile(dir .. "lib/toggle.lua")
local tree_mod = dofile(dir .. "lib/tree.lua")
local render = dofile(dir .. "lib/render.lua")
local switch = dofile(dir .. "lib/switch.lua")
local repo_mod = dofile(dir .. "lib/repo.lua")
local nav = dofile(dir .. "lib/nav.lua")
local info = dofile(dir .. "lib/info.lua")

local terminal = "com.superlogical.terminal"
local window_id = rex.args.window
local session_id = rex.args.session or rex.session_id
local block_id = rex.block_id

local P = {
	cols = 32,
	rows = 24,
	folds = {},
	selected_key = nil,
	sel = 1,
	scroll = 0,
	status = nil,
	status_err = false,
	status_until = 0,
	raw = {},
	sessions = {},
	cwd_repo = {},
	labels = {},
	live = {},
	focus = nil,
	tree = nil,
	repo = nil,
	rows = {},
	filter = "",
	filtering = false,
	show_info = false,
	show_help = false,
	dirty = true,
}

local function utc_offset_min()
	local z = os.date("%z")
	local sign, h, m = tostring(z):match("^([+-])(%d%d)(%d%d)$")
	if not sign then
		return 0
	end
	return (sign == "-" and -1 or 1) * (tonumber(h) * 60 + tonumber(m))
end
local UTC_OFFSET = utc_offset_min()

local sgr = { reset = "\27[0m", bold = "\27[1m", dim = "\27[2m", red = "\27[31m", cyan = "\27[36m" }

local function exec(argv)
	local ok, r = pcall(rex.exec, argv, { timeout = 5 })
	return ok and r or nil
end

local function now()
	return os.time()
end

local function set_status(msg, is_err)
	P.status, P.status_err, P.status_until = msg, is_err, now() + 5
	P.dirty = true
end

-- Data ------------------------------------------------------------------------
local function read_changed(name)
	local text = sys.read_file(state.path(name))
	if text == P.raw[name] then
		return nil
	end
	P.raw[name] = text
	return text and json.decode(text) or false
end

local function poll()
	local changed_tree = false
	local v = read_changed("index.json")
	if v ~= nil then
		P.sessions = v and v.sessions or {}
		P.cwd_repo = v and v.repos or {}
		P.labels = v and v.labels or {}
		changed_tree = true
	end
	v = read_changed("focus.json")
	if v ~= nil then
		P.focus = v and v.windows and v.windows[window_id] or nil
		changed_tree = true
	end
	v = read_changed("live.json")
	if v ~= nil then
		P.live = v and v.sessions or {}
		P.dirty = true
	end
	if changed_tree then
		local repo = P.focus and P.focus.repo
		P.repo = repo
		P.tree = repo and tree_mod.build(P.sessions, function(cwd)
			return P.cwd_repo[cwd]
		end, repo) or nil
		P.dirty = true
	end
end

local function rebuild_rows()
	local live = {}
	for id, l in pairs(P.live) do
		live[id] = { state = l.state }
	end
	P.rows = P.tree and render.rows(P.tree, { folds = P.folds, live = live, now = now(), filter = P.filter, utc_offset = UTC_OFFSET }) or {}
	-- keep the selection on the same row; otherwise the first session
	local found
	for i, r in ipairs(P.rows) do
		if r.kind ~= "ghost" and r.key and r.key == P.selected_key then
			found = i
			break
		end
	end
	if not found then
		for i, r in ipairs(P.rows) do
			if r.kind == "session" then
				found = i
				break
			end
		end
	end
	P.sel = found or 1
	local r = P.rows[P.sel]
	P.selected_key = r and r.key or nil
end

-- Drawing -----------------------------------------------------------------------
local function draw()
	rebuild_rows()
	local out = { "\27[?2026h" }
	-- one column short: a full last column leaves the cursor pending-wrap and EL would erase it
	local width, height = math.max(10, P.cols - 1), P.rows_h or P.rows
	-- footer: the status (wrapped, up to 3 lines), the filter, or key hints
	local footer_lines
	if P.filtering then
		footer_lines = { sgr.cyan .. info.filter_footer(P.filter, true, width) .. sgr.reset }
	elseif P.status and now() < P.status_until then
		footer_lines = info.wrap(P.status, width, 3)
		for i, l in ipairs(footer_lines) do
			footer_lines[i] = (P.status_err and sgr.red or sgr.cyan) .. l .. sgr.reset
		end
	elseif P.filter ~= "" then
		footer_lines = { sgr.cyan .. info.filter_footer(P.filter, false, width) .. sgr.reset }
	else
		footer_lines = { sgr.dim .. render.clip(info.footer_hint(width), width) .. sgr.reset }
	end
	local total_h = math.max(1, height - 1 - #footer_lines)
	-- inline box: info (p) or help (?)
	local box = {}
	if P.show_help then
		box = info.help_lines(width)
	elseif P.show_info then
		local r = P.rows[P.sel]
		local node = r and r.node
		box = info.lines(node, { width = width, state = node and P.live[node.id] and P.live[node.id].state, utc_offset = UTC_OFFSET })
	end
	local box_h = math.min(#box, math.max(0, math.floor(total_h * 0.7)))
	local body_h = math.max(1, total_h - box_h)
	-- header
	local title
	if not P.focus then
		title = "waiting for focus info..."
	elseif not P.repo then
		title = "no repo for focused pane"
	else
		title = repo_mod.label(P.repo) .. " (" .. (P.tree and P.tree.count or 0) .. ")"
		if P.filter ~= "" then
			title = title .. " /" .. P.filter
		end
	end
	out[#out + 1] = "\27[1;1H" .. sgr.bold .. render.clip(title, width) .. sgr.reset .. "\27[K"
	-- body
	if P.sel - 1 < P.scroll then
		P.scroll = P.sel - 1
	elseif P.sel > P.scroll + body_h then
		P.scroll = P.sel - body_h
	end
	P.scroll = math.max(0, math.min(P.scroll, math.max(0, #P.rows - body_h)))
	local lines = render.lines(P.rows, { width = width, color = true, selected = P.sel })
	for i = 1, body_h do
		local line = lines[P.scroll + i]
		out[#out + 1] = string.format("\27[%d;1H%s\27[K", i + 1, line or "")
	end
	for i = 1, box_h do
		out[#out + 1] = string.format("\27[%d;1H%s%s%s\27[K", 1 + body_h + i, sgr.dim, box[i], sgr.reset)
	end
	for i, l in ipairs(footer_lines) do
		out[#out + 1] = string.format("\27[%d;1H%s\27[K", height - #footer_lines + i, l)
	end
	out[#out + 1] = "\27[?2026l"
	io.write(table.concat(out))
	io.flush()
end

local function sync_size()
	local ok, size = pcall(rex.block.call, terminal, "size", { session_id = session_id, block_id = block_id })
	if ok and size and size.columns and (size.columns ~= P.cols or size.rows ~= P.rows_h) then
		P.cols, P.rows_h = size.columns, size.rows
		io.write("\27[2J")
		P.dirty = true
	end
end

-- Actions ------------------------------------------------------------------------
local function select_row(i)
	if i ~= P.sel and P.rows[i] then
		P.sel = i
		P.selected_key = P.rows[i].key
		P.dirty = true
	end
end

local function toggle_fold()
	if nav.toggle(P.rows, P.sel, P.folds) then
		P.dirty = true
	end
end

local rewind_hint = "use /rewind (Esc Esc) to pick this branch"

--- The session row Enter/o/f act on; the status line says why when none.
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

local function make_ctx()
	return {
		session_id = session_id,
		window_id = window_id,
		anchor = P.focus and P.focus.last_work_block or nil,
	}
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
	local ok, msg, is_err = pcall(switch.activate, make_ctx(), s, P.live, { split = force_split })
	if not ok then
		return set_status("switch failed: " .. tostring(msg), true)
	end
	if r.kind == "branch" and not is_err then
		msg = tostring(msg) .. " - " .. rewind_hint
	end
	set_status(msg, is_err)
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
	local ok, msg, is_err = pcall(switch.fork, make_ctx(), s)
	if not ok then
		return set_status("fork failed: " .. tostring(msg), true)
	end
	set_status(msg, is_err)
end

local function quit()
	io.write("\27[?25h\27[?1049l")
	exec({ "/bin/sh", "-c", "stty sane </dev/tty" })
	rex.call("block.close", { session_id = session_id, block_id = block_id })
	rex.sleep(0.5)
	rex.stop(0)
end

local function read_byte()
	for _ = 1, 5 do
		local c = io.read(1)
		if c then
			return c
		end
		rex.sleep(0.002)
	end
end

local function escape()
	local intro = read_byte()
	if intro == nil then
		return "esc" -- a bare Esc
	end
	if intro ~= "[" and intro ~= "O" then
		return nil
	end
	local body = ""
	while #body < 16 do
		local c = read_byte()
		if not c then
			return nil
		end
		body = body .. c
		if c:match("[@-~]") then
			break
		end
	end
	return ({ A = "up", B = "down", C = "right", D = "left" })[body]
end

local function key(k)
	if k == "\27" then
		k = escape()
	end
	if not k then
		return
	end
	if P.filtering then
		-- incremental: every key edits the text; the tree follows at once
		if k == "esc" then
			P.filter, P.filtering = "", false
		elseif k == "\r" or k == "\n" then
			P.filtering = false
		elseif k == "up" or k == "down" then
			select_row(nav.move(P.rows, P.sel, k == "down" and 1 or -1))
		elseif #k == 1 or k:byte(1) >= 194 then
			P.filter = nav.edit(P.filter, k)
		end
		return
	end
	if k == "esc" then
		if P.filter ~= "" then
			P.filter = ""
		else
			P.show_info, P.show_help = false, false
		end
	elseif k == "j" or k == "down" then
		select_row(nav.move(P.rows, P.sel, 1))
	elseif k == "k" or k == "up" then
		select_row(nav.move(P.rows, P.sel, -1))
	elseif k == "g" then
		select_row(nav.top(P.rows))
	elseif k == "G" then
		select_row(nav.bottom(P.rows))
	elseif k == "\r" or k == "\n" then
		open_selected()
	elseif k == "o" then
		open_selected(true)
	elseif k == "f" then
		fork_selected()
	elseif k == "h" or k == "left" then
		select_row(nav.fold(P.rows, P.sel, P.folds))
	elseif k == "l" or k == "right" then
		nav.unfold(P.rows, P.sel, P.folds)
	elseif k == " " then
		toggle_fold()
	elseif k == "p" then
		P.show_info, P.show_help = not P.show_info, false
	elseif k == "?" then
		P.show_help, P.show_info = not P.show_help, false
	elseif k == "/" then
		P.filtering = true
	elseif k == "r" then
		toggle.request_rescan()
		set_status("rescanning...", false)
	elseif k == "q" then
		quit()
	end
end

-- Main loop -----------------------------------------------------------------------
exec({ "/bin/sh", "-c", "stty -icanon -echo min 0 time 0 </dev/tty" })
io.write("\27[?1049h\27[?25l\27[2J")
sync_size()
-- os.clock counts CPU time and sleeping uses none, so timing is by iterations:
-- each idle one sleeps 30 ms (poll about every 250 ms, resize check every second).
local iter = 0
local ok, err = pcall(function()
	while true do
		iter = iter + 1
		if iter % 8 == 1 then
			poll()
		end
		if iter % 33 == 0 then
			sync_size()
			-- ages and the status line expire with time
			P.dirty = true
		end
		local k = io.read(1)
		if k then
			local kok, kerr = pcall(key, k)
			if not kok then
				set_status(tostring(kerr), true)
			end
			P.dirty = true
		end
		if P.dirty then
			P.dirty = false
			local dok, derr = pcall(draw)
			if not dok then
				io.write("\27[H\27[2J" .. tostring(derr))
			end
		end
		if not k then
			rex.sleep(0.03)
		end
	end
end)
io.write("\27[?25h\27[?1049l")
exec({ "/bin/sh", "-c", "stty sane </dev/tty" })
if not ok then
	io.write("session tree panel stopped: " .. tostring(err) .. "\n")
	rex.sleep(5)
end
