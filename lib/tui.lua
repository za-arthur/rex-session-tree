-- Terminal plumbing for dashboard.lua: raw tty, key reading, size sync and the
-- common key handling (move, fold, filter). Nothing here knows about sessions.
local dir = debug.getinfo(1, "S").source:match("^@?(.*/)") or "./"
local nav = dofile(dir .. "nav.lua")
local render = dofile(dir .. "render.lua")
local mouse = dofile(dir .. "mouse.lua")

local M = {}

M.terminal = "com.superlogical.terminal"

function M.exec(argv)
	local ok, r = pcall(rex.exec, argv, { timeout = 5 })
	return ok and r or nil
end

--- Raw tty, alternate screen, hidden cursor, mouse reporting (SGR).
function M.enter()
	M.exec({ "/bin/sh", "-c", "stty -icanon -echo min 0 time 0 </dev/tty" })
	io.write("\27[?1049h\27[?25l\27[2J" .. mouse.ON)
	io.flush()
end

--- Mouse reporting off (also called alone when the block is closed from outside).
function M.mouse_off()
	pcall(function()
		io.write(mouse.OFF)
		io.flush()
	end)
end

--- Back to the normal screen and a sane tty; mouse reporting off.
function M.leave()
	io.write(mouse.OFF .. "\27[?25h\27[?1049l")
	io.flush()
	M.exec({ "/bin/sh", "-c", "stty sane </dev/tty" })
end

function M.read_byte()
	for _ = 1, 5 do
		local c = io.read(1)
		if c then
			return c
		end
		rex.sleep(0.002)
	end
end

--- After an ESC byte: "esc" for a bare Esc, "up"/"down"/"left"/"right" for
--- arrows, a table (lib/mouse.lua parse) for an SGR mouse report, nil for any
--- other sequence (swallowed).
function M.escape()
	local intro = M.read_byte()
	if intro == nil then
		return "esc"
	end
	if intro ~= "[" and intro ~= "O" then
		return nil
	end
	local body = ""
	while #body < 24 do
		local c = M.read_byte()
		if not c then
			return nil
		end
		body = body .. c
		if c:match("[@-~]") then
			break
		end
	end
	if body:sub(1, 1) == "<" then
		return mouse.parse(body)
	end
	return ({ A = "up", B = "down", C = "right", D = "left" })[body]
end

--- First byte already read -> a key name (single chars stay as they are).
function M.key_of(k)
	if k == "\27" then
		return M.escape()
	end
	return k
end

--- Reads the pane size into P.cols / P.rows_h; true when it changed.
function M.sync_size(P, session_id, block_id)
	local ok, size = pcall(rex.block.call, M.terminal, "size", { session_id = session_id, block_id = block_id })
	if ok and size and size.columns and (size.columns ~= P.cols or size.rows ~= P.rows_h) then
		P.cols, P.rows_h = size.columns, size.rows
		io.write("\27[2J")
		P.dirty = true
		return true
	end
	return false
end

function M.utc_offset_min()
	local z = os.date("%z")
	local sign, h, m = tostring(z):match("^([+-])(%d%d)(%d%d)$")
	if not sign then
		return 0
	end
	return (sign == "-" and -1 or 1) * (tonumber(h) * 60 + tonumber(m))
end

--- Rebuilds P.rows from P.tree, P.live (sessionId -> { state }), P.folds and
--- P.filter, and keeps the selection on the same row (else the first session).
function M.rebuild_rows(P, now, utc_offset)
	local live = {}
	for id, l in pairs(P.live) do
		live[id] = { state = l.state }
	end
	P.rows = P.tree and render.rows(P.tree, { folds = P.folds, live = live, now = now, filter = P.filter, utc_offset = utc_offset }) or {}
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

--- Rebuilds the rows only when something marked them stale (P.rows_dirty): the
--- tree, the live map, a fold, the filter or the clock changed. Moving the
--- selection does not. Returns true when it rebuilt.
function M.ensure_rows(P, now, utc_offset)
	if not P.rows_dirty then
		return false
	end
	P.rows_dirty = false
	M.rebuild_rows(P, now, utc_offset)
	return true
end

--- Moves the selection to row i.
function M.select_row(P, i)
	if i ~= P.sel and P.rows[i] then
		P.sel = i
		P.selected_key = P.rows[i].key
		P.dirty = true
	end
end

-- The key handling itself; common_key adds the rows_dirty bookkeeping.
local function handle_key(P, k)
	if P.filtering then
		-- incremental: every key edits the text; the tree follows at once
		if k == "esc" then
			P.filter, P.filtering = "", false
		elseif k == "\r" or k == "\n" then
			P.filtering = false
		elseif k == "up" or k == "down" then
			M.select_row(P, nav.move(P.rows, P.sel, k == "down" and 1 or -1))
		elseif #k == 1 or k:byte(1) >= 194 then
			P.filter = nav.edit(P.filter, k)
		end
		return true
	end
	if k == "esc" then
		if P.filter ~= "" then
			P.filter = ""
			return true
		end
		return false
	elseif k == "j" or k == "down" then
		M.select_row(P, nav.move(P.rows, P.sel, 1))
	elseif k == "k" or k == "up" then
		M.select_row(P, nav.move(P.rows, P.sel, -1))
	elseif k == "g" then
		M.select_row(P, nav.top(P.rows))
	elseif k == "G" then
		M.select_row(P, nav.bottom(P.rows))
	elseif k == "h" or k == "left" then
		M.select_row(P, nav.fold(P.rows, P.sel, P.folds))
	elseif k == "l" or k == "right" then
		nav.unfold(P.rows, P.sel, P.folds)
	elseif k == " " then
		if nav.toggle(P.rows, P.sel, P.folds) then
			P.dirty = true
		end
	elseif k == "/" then
		P.filtering = true
	else
		return false
	end
	return true
end

--- Keys of the dashboard that move, fold and filter. P: rows, sel,
--- selected_key, folds, filter, filtering, dirty. Returns true when the key was
--- consumed. Esc is consumed only to leave the filter (typed or set); anything
--- else about Esc is the caller's. rows_dirty is set when the rows must be
--- rebuilt (a fold or filter change, not a plain move).
function M.common_key(P, k)
	local consumed = handle_key(P, k)
	if consumed and (P.filtering or k == "esc" or k == "h" or k == "left" or k == "l" or k == "right" or k == " " or k == "/") then
		P.rows_dirty = true
	end
	return consumed
end

--- Moves the selection by the wheel: n rows (negative = up).
function M.wheel(P, n)
	local step = n < 0 and -1 or 1
	local i = P.sel
	for _ = 1, math.abs(n) do
		i = nav.move(P.rows, i, step)
	end
	M.select_row(P, i)
end

--- Reads every key waiting on the tty (non-blocking) and passes each to
--- on_key(key) (mouse reports to on_mouse(event) instead); errors go to
--- on_error. Returns how many keys and reports were read.
function M.poll_keys(on_key, on_error, on_mouse)
	local n = 0
	while true do
		local k = io.read(1)
		if not k then
			return n
		end
		n = n + 1
		local key = M.key_of(k)
		if type(key) == "table" then
			local ok, err = pcall(on_mouse or function() end, key)
			if not ok and on_error then
				on_error(tostring(err))
			end
		elseif key then
			local ok, err = pcall(on_key, key)
			if not ok and on_error then
				on_error(tostring(err))
			end
		end
	end
end

return M
