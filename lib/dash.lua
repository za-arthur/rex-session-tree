-- PURE decisions and drawing for the floating dashboard (dashboard.lua and the
-- action in init.lua): layout by width, the frame (header, tree, info column,
-- footer), window state from the origin pane plus the live map, which project
-- folders to scan first, the float's size and place, and what to do after an
-- action. No I/O, no rex calls.
local dir = debug.getinfo(1, "S").source:match("^@?(.*/)") or "./"
local render = dofile(dir .. "render.lua")
local info = dofile(dir .. "info.lua")

local M = {}

M.LABEL = "Session Tree Dashboard"
M.MIN_WIDE = 70 -- columns; narrower floats get the single-column layout
M.WANT_COLS, M.WANT_ROWS = 100, 30
local terminal = "com.superlogical.terminal"

-- Layout -------------------------------------------------------------------------
--- cols: the pane's width. wide: tree and info column side by side.
--- width is one less than cols (a full last column leaves the cursor pending-wrap).
function M.layout(cols)
	local width = math.max(10, cols - 1)
	if cols < M.MIN_WIDE then
		return { wide = false, width = width, tree_w = width, info_w = 0, sep = 0 }
	end
	local sep = 3
	local tree_w = math.floor(width * 0.6)
	return { wide = true, width = width, tree_w = tree_w, info_w = width - tree_w - sep, sep = sep }
end

--- p: wide layouts show the info column unless switched off (show == false);
--- narrow ones show a box only when switched on (show == true).
function M.info_visible(wide, show)
	if wide then
		return show ~= false
	end
	return show == true
end

--- The value `show` takes after pressing p.
function M.toggle_info(wide, show)
	return not M.info_visible(wide, show)
end

function M.header(o)
	if o.waiting then
		return "scanning sessions..."
	elseif not o.repo then
		return o.scanning and "no repo for the origin pane - scanning..." or "no repo for the origin pane"
	end
	local parts = { render.clip(o.label or "?", 40) }
	if o.branch and o.branch ~= "" then
		parts[#parts + 1] = o.branch
	end
	parts[#parts + 1] = (o.count or 0) .. ((o.count or 0) == 1 and " session" or " sessions")
	if o.filter and o.filter ~= "" then
		parts[#parts + 1] = "/" .. o.filter
	end
	if o.scanning then
		parts[#parts + 1] = "scanning..."
	end
	return table.concat(parts, " · ")
end

function M.footer_hint(width)
	if width >= 82 then
		return "j/k move  Enter open  o split  f fork  h/l fold  p info  / find  ? help  q/Esc close"
	elseif width >= 60 then
		return "j/k move  Enter open  o split  f fork  / find  ? help  q close"
	elseif width >= 44 then
		return "j/k move  Enter open  f fork  p info  / find  ? help"
	end
	return "↵ open  f fork  / find  ? help"
end

--- Footer lines as { text, style } (style: "cyan", "red" or "dim").
function M.footer(o, width)
	local out = {}
	if o.filtering then
		out[1] = { info.filter_footer(o.filter, true, width), "cyan" }
	elseif o.status then
		for _, l in ipairs(info.wrap(o.status, width, 3)) do
			out[#out + 1] = { l, o.status_err and "red" or "cyan" }
		end
	elseif o.filter and o.filter ~= "" then
		out[1] = { info.filter_footer(o.filter, false, width), "cyan" }
	else
		out[1] = { render.clip(M.footer_hint(width), width), "dim" }
	end
	return out
end

function M.help_entries()
	local out = {}
	for _, h in ipairs(info.help) do
		if h[1] == "q" then
			out[#out + 1] = { "q / Esc", "close (Esc clears a filter first)" }
		elseif h[1] == "p" then
			out[#out + 1] = { "p", "info column on/off" }
		elseif h[1] ~= "r" then
			out[#out + 1] = h
		end
	end
	return out
end

--- Keeps the selected row inside [scroll+1, scroll+body_h]; returns the scroll.
function M.scroll_for(sel, scroll, body_h, nrows)
	if sel - 1 < scroll then
		scroll = sel - 1
	elseif sel > scroll + body_h then
		scroll = sel - body_h
	end
	return math.max(0, math.min(scroll, math.max(0, nrows - body_h)))
end

local sgr = { reset = "\27[0m", bold = "\27[1m", dim = "\27[2m", red = "\27[31m", cyan = "\27[36m" }

--- The whole screen as an array of lines (header, body, footer), each at most
--- `cols - 1` columns wide. o = {
---   cols, rows, color,
---   header, footer = { {text, style} },       -- footer from M.footer
---   rows_r, sel, scroll, folds-free render rows,
---   node, state, utc_offset,                  -- the selected session, for the info column
---   show_info, show_help }
--- Returns { lines = {...}, scroll = n, geo = { top, body_h, tree_w, scroll } }.
function M.frame(o)
	local lay = M.layout(o.cols)
	local width = lay.width
	local color = o.color
	local function paint(style, text)
		if color and style and sgr[style] then
			return sgr[style] .. text .. sgr.reset
		end
		return text
	end
	local lines = { paint("bold", render.clip(o.header or "", width)) }
	local footer = o.footer or {}
	local total_h = math.max(1, o.rows - 1 - #footer)
	local side -- lines shown beside the tree (wide)
	local box = {} -- lines shown under the tree (narrow)
	local content
	if o.show_help then
		content = info.help_lines(lay.wide and lay.info_w or width, M.help_entries())
	elseif M.info_visible(lay.wide, o.show_info) then
		content = info.lines(o.node, {
			width = lay.wide and lay.info_w or width,
			state = o.state,
			utc_offset = o.utc_offset,
		})
	end
	if lay.wide then
		side = content
	elseif content then
		box = content
	end
	local box_h = math.min(#box, math.max(0, math.floor(total_h * 0.7)))
	local body_h = math.max(1, total_h - box_h)
	local scroll = M.scroll_for(o.sel, o.scroll or 0, body_h, #o.rows_r)
	local tree_lines = render.lines(o.rows_r, { width = lay.tree_w, color = color, selected = o.sel })
	local sep = paint("dim", " │ ")
	for i = 1, body_h do
		local left = tree_lines[scroll + i] or string.rep(" ", lay.tree_w)
		if lay.wide then
			local right = side and side[i] or ""
			lines[#lines + 1] = left .. sep .. paint("dim", right)
		else
			lines[#lines + 1] = left
		end
	end
	for i = 1, box_h do
		lines[#lines + 1] = paint("dim", box[i])
	end
	for _, f in ipairs(footer) do
		lines[#lines + 1] = paint(f[2], f[1])
	end
	-- geo: where the tree is on screen (1-based cells), for the mouse (lib/mouse.lua)
	return { lines = lines, scroll = scroll, geo = { top = 2, body_h = body_h, tree_w = lay.tree_w, scroll = scroll } }
end

-- Windows and blocks -----------------------------------------------------------------
--- Terminal blocks of one session view that can hold a Claude: { block_id,
--- session_id, window_id, tiled } (not the dashboard).
function M.terminal_blocks(view, session_id)
	local out = {}
	for _, w in ipairs(view and view.windows or {}) do
		for _, layer in ipairs(w.layers or {}) do
			for _, b in ipairs(layer.blocks or {}) do
				if b.creator_name == terminal and b.label ~= M.LABEL then
					out[#out + 1] = { block_id = b.block_id, session_id = session_id, window_id = w.window_id, tiled = layer.kind == "tiled" }
				end
			end
		end
	end
	return out
end

--- Pids of a `process` result: the foreground process and its ancestors.
function M.pid_set(process)
	local set = {}
	if type(process) ~= "table" then
		return set
	end
	if process.foreground and process.foreground.pid then
		set[process.foreground.pid] = true
	end
	for _, a in ipairs(process.ancestors or {}) do
		if a.pid then
			set[a.pid] = true
		end
	end
	return set
end

--- The shape lib/live.lua attach_blocks wants: block_id -> { session_id,
--- window_id, pids }. entries from terminal_blocks, procs: block_id -> process.
function M.blocks_map(entries, procs)
	local out = {}
	for _, e in ipairs(entries) do
		out[e.block_id] = { session_id = e.session_id, window_id = e.window_id, pids = M.pid_set(procs[e.block_id]) }
	end
	return out
end

--- The window state switch.plan wants, from the origin pane and the live
--- blocks map: the origin pane is the "last work block" (the pane the user
--- came from). window_id falls back to the one passed in.
function M.window_state(origin, blocks, window_id)
	local b = origin and blocks[origin]
	return { window_id = (b and b.window_id) or window_id, last_work_block = b and origin or nil }
end

--- The pane the dashboard is about: the focused one unless it is a dashboard, else the first pane of the tab that is neither. window is
--- one entry of session.view's windows. Returns a block id or nil.
function M.pick_origin(window, focused)
	local first, first_float
	for _, layer in ipairs(window and window.layers or {}) do
		for _, b in ipairs(layer.blocks or {}) do
			if b.creator_name == terminal and b.label ~= M.LABEL then
				if b.block_id == focused then
					return focused
				end
				if layer.kind == "tiled" then
					first = first or b.block_id
				else
					first_float = first_float or b.block_id
				end
			end
		end
	end
	return first or first_float
end

--- Folder of a terminal `pwd` result ("file://host/path", percent-encoded).
function M.pwd_path(url)
	local path = type(url) == "string" and url:match("^file://[^/]*(/.*)$")
	if not path then
		return nil
	end
	return (path:gsub("%%(%x%x)", function(h)
		return string.char(tonumber(h, 16))
	end))
end

--- The dashboard of a window: { layer_id, block_id, tiled } or nil. A floating
--- one wins over a docked one (the toggle closes that first).
function M.find_dashboard(window)
	local found
	for _, layer in ipairs(window and window.layers or {}) do
		for _, b in ipairs(layer.blocks or {}) do
			if b.label == M.LABEL then
				local d = { layer_id = layer.layer_id, block_id = b.block_id, tiled = layer.kind == "tiled" }
				if not d.tiled then
					return d
				end
				found = found or d
			end
		end
	end
	return found
end

--- Where a block sits in a session.view snapshot: { window_id, layer_id, tiled,
--- focused_block_id, window } or nil. Anything but a "tiled" layer counts as
--- floating (as Rex says to draw unknown kinds).
function M.placement(view, block_id)
	if not block_id then
		return nil
	end
	for _, w in ipairs(view and view.windows or {}) do
		for _, layer in ipairs(w.layers or {}) do
			for _, b in ipairs(layer.blocks or {}) do
				if b.block_id == block_id then
					return {
						window_id = w.window_id,
						layer_id = layer.layer_id,
						tiled = layer.kind == "tiled",
						focused_block_id = w.focused_block_id,
						window = w,
					}
				end
			end
		end
	end
	return nil
end

--- After a successful Enter / o / f: close the dashboard only while it floats.
--- Docked (tiled) it stays; so does a dashboard whose place is unknown.
function M.should_close_after_action(place)
	return place ~= nil and not place.tiled
end

--- A docked dashboard follows the focused pane of its window. Returns the new
--- origin block id when the window's focus is a terminal pane that is not a
--- dashboard and not the current origin; nil otherwise (floating, no focus,
--- focus on the dashboard itself or on the origin already).
function M.follow_origin(place, own_block, origin)
	if not place or not place.tiled then
		return nil
	end
	local f = place.focused_block_id
	if not f or f == own_block or f == origin then
		return nil
	end
	for _, layer in ipairs(place.window and place.window.layers or {}) do
		for _, b in ipairs(layer.blocks or {}) do
			if b.block_id == f and b.creator_name == terminal and b.label ~= M.LABEL then
				return f
			end
		end
	end
	return nil
end

--- What the toggle action does in a window: open when there is no dashboard;
--- close a floating one; a docked one is focused when it is not, else closed.
--- Returns { action = "open"|"close_layer"|"focus"|"close_block", layer_id, block_id }.
function M.toggle_plan(window)
	local d = M.find_dashboard(window)
	if not d then
		return { action = "open" }
	end
	if not d.tiled then
		return { action = "close_layer", layer_id = d.layer_id, block_id = d.block_id }
	end
	if window.focused_block_id ~= d.block_id then
		return { action = "focus", layer_id = d.layer_id, block_id = d.block_id }
	end
	return { action = "close_block", layer_id = d.layer_id, block_id = d.block_id }
end

--- Rectangle { x, y, w, h } (fractions) of a block in a layout node.
function M.find_rect(node, block_id)
	if type(node) ~= "table" then
		return nil
	end
	if node.block_id == block_id then
		return node.rect
	end
	if node.split then
		return M.find_rect(node.split.before, block_id) or M.find_rect(node.split.after, block_id)
	end
end

--- Cells of the whole window from one pane's cells and its rectangle.
function M.window_cells(size, rect)
	if not size or not size.columns or not size.rows then
		return nil
	end
	local w, h = rect and rect[3] or 1, rect and rect[4] or 1
	if w <= 0 or h <= 0 then
		w, h = 1, 1
	end
	return math.floor(size.columns / w + 0.5), math.floor(size.rows / h + 0.5)
end

--- Centred float of about want_cols x want_rows cells in a window of
--- win_cols x win_rows, clamped to the window (one cell of margin each side).
--- Returns bounds { x, y, w, h } as fractions.
function M.bounds(win_cols, win_rows, want_cols, want_rows)
	local function axis(win, want)
		local size = math.max(10, math.min(want, win - 2))
		size = math.min(size, win)
		local f = math.floor(size / win * 1000) / 1000
		local pos = math.floor((1 - f) / 2 * 1000) / 1000
		return pos, f
	end
	local x, w = axis(win_cols, want_cols or M.WANT_COLS)
	local y, h = axis(win_rows, want_rows or M.WANT_ROWS)
	return { x, y, w, h }
end

--- What to do once switch.activate / switch.fork returned (message, is_err,
--- block, rex_session): put focus on the target pane and, when the dashboard
--- floats (place from M.placement), close it; a docked one stays open. An error
--- keeps it open and shows the message. Returns { close, message, err,
--- focus_block, focus_session }.
function M.after_action(msg, is_err, block, rex_session, place)
	if is_err then
		return { close = false, message = msg, err = true }
	end
	return {
		close = M.should_close_after_action(place),
		message = msg,
		focus_block = block,
		focus_session = rex_session,
	}
end

-- Scan order -------------------------------------------------------------------------
--- Folder of Claude's project dir for a path: ".../projects/<slug>/<id>.jsonl".
function M.project_dir(path)
	return tostring(path):match("/projects/([^/]+)/[^/]+$")
end

--- How Claude names a project folder: every non-alphanumeric becomes "-".
function M.slug(cwd)
	return (tostring(cwd):gsub("[^%w]", "-"))
end

--- The checkout folder of a repo key ("/x/r/.git" -> "/x/r", "cwd:/x" -> "/x").
function M.repo_root(key)
	if not key then
		return nil
	end
	local p = key:gsub("^cwd:", ""):gsub("/+$", "")
	p = p:gsub("/%.git$", "")
	return p ~= "" and p or nil
end

--- Which project folders hold the repo's sessions? The slug is lossy, so this
--- is a guess in two parts: folders whose name starts with the slug of the
--- repo folder or of the origin cwd (also worktrees below it), and folders
--- the manifest lists for the repo (some session there has a cwd in it).
--- names: folder names to consider; repos_of(name) -> array of repo keys the
--- manifest knows for it. Returns the matching names, sorted.
function M.repo_slugs(key, origin_cwd, names, repos_of)
	local prefixes = {}
	for _, p in ipairs({ M.repo_root(key), origin_cwd }) do
		if p and p ~= "" then
			prefixes[#prefixes + 1] = M.slug(p)
		end
	end
	local out = {}
	for _, name in ipairs(names) do
		local hit = false
		for _, k in ipairs(repos_of(name) or {}) do
			hit = hit or k == key
		end
		for _, pre in ipairs(prefixes) do
			hit = hit or name:sub(1, #pre) == pre
		end
		if hit then
			out[#out + 1] = name
		end
	end
	table.sort(out)
	return out
end

return M
