-- PURE: SGR mouse reports and what a click or wheel turn does. No I/O, no rex
-- calls. The terminal sends "ESC [ < b ; x ; y M" (press, wheel, motion) or
-- "... m" (release), 1-based cells; M.parse takes what follows "ESC [".
local dir = debug.getinfo(1, "S").source:match("^@?(.*/)") or "./"
local render = dofile(dir .. "render.lua")

local M = {}

M.ON = "\27[?1000h\27[?1006h" -- button press/release and wheel, SGR encoding
M.OFF = "\27[?1006l\27[?1002l\27[?1000l"
M.DOUBLE = 0.4 -- seconds between two clicks that count as a double click
M.WHEEL_ROWS = 3

--- "<0;12;34M" -> { kind = "press"|"release"|"motion"|"wheel", button = 0 left,
--- 1 middle, 2 right (nil for wheel), dir = -1 up / 1 down (wheel), x, y,
--- ctrl, shift, alt }, or nil when it is not an SGR mouse report.
function M.parse(body)
	local b, x, y, f = tostring(body):match("^<(%d+);(%d+);(%d+)([Mm])$")
	if not b then
		return nil
	end
	b, x, y = tonumber(b), tonumber(x), tonumber(y)
	local ev = {
		x = x, y = y,
		shift = math.floor(b / 4) % 2 == 1,
		alt = math.floor(b / 8) % 2 == 1,
		ctrl = math.floor(b / 16) % 2 == 1,
	}
	local low = b % 4
	if math.floor(b / 64) % 2 == 1 then
		ev.kind = "wheel"
		ev.dir = low == 0 and -1 or (low == 1 and 1 or 0) -- 2, 3: horizontal
	elseif math.floor(b / 32) % 2 == 1 then
		ev.kind, ev.button = "motion", low
	else
		ev.kind, ev.button = (f == "M") and "press" or "release", low
	end
	return ev
end

--- Where the row at screen line `y` is: the rows shown are rows[scroll+1 ..
--- scroll+body_h], on screen lines top .. top+body_h-1 (geo comes from
--- dash.frame). Returns the row index or nil.
function M.row_at(geo, nrows, y)
	local i = y - geo.top + 1
	if i < 1 or i > geo.body_h then
		return nil
	end
	i = i + geo.scroll
	return i <= nrows and i or nil
end

--- What a mouse event does. ev from M.parse; geo = { top, body_h, tree_w,
--- scroll } from the last frame; rows = the rows drawn; sel = selected row;
--- last = { key, t } of the previous press (or nil); now in seconds;
--- opts.filtering: the filter prompt is open (a click only selects then, so it
--- does not confirm or open anything by accident).
--- Returns an action and the new `last`:
---   { act = "scroll", delta = +-3 }  wheel: move the selection (anywhere)
---   { act = "select", row = i }
---   { act = "fold", row = i }        left press on the fold glyph of a foldable row
---   { act = "open", row = i }        a click on the selected row or a double click: what Enter does
--- nil when nothing happens: header, footer, the info column or its separator,
--- empty space, a ghost row, other buttons, releases and motion.
function M.decide(ev, geo, rows, sel, last, now, opts)
	opts = opts or {}
	if ev.kind == "wheel" then
		if ev.dir == 0 then
			return nil, last
		end
		return { act = "scroll", delta = ev.dir * M.WHEEL_ROWS }, last
	end
	if ev.kind ~= "press" or ev.button ~= 0 then
		return nil, last
	end
	if ev.x < 1 or ev.x > geo.tree_w then
		return nil, last
	end
	local i = M.row_at(geo, #rows, ev.y)
	local r = i and rows[i]
	if not r or r.kind == "ghost" then
		return nil, last
	end
	local mc = render.marker_col(r)
	if r.foldable and ev.x >= math.max(1, mc - 1) and ev.x <= mc + 1 then
		return { act = "fold", row = i }, { key = r.key, t = now }
	end
	local double = last and last.key == r.key and now - last.t <= M.DOUBLE
	local act = (i == sel or double) and not opts.filtering and "open" or "select"
	return { act = act, row = i }, { key = r.key, t = now }
end

return M
