-- PURE: tree + folds + width -> lines (+ a row per line, the hit map).
-- Glyphs: ● busy, ○ idle, ◌ live outside Rex (read-only, marked RO).
local tree_mod_dir = debug.getinfo(1, "S").source:match("^@?(.*/)") or "./"
local tree = dofile(tree_mod_dir .. "tree.lua")

local M = {}

M.glyph = { busy = "●", idle = "○", ro = "◌", run = "◦" }

--- Display width: one column per UTF-8 character.
function M.width(s)
	local _, n = s:gsub("[^\128-\191]", "")
	return n
end

--- Cuts to n columns, ending with … when something was dropped.
function M.clip(s, n)
	if n <= 0 then
		return ""
	end
	if M.width(s) <= n then
		return s
	end
	local out, w, i = {}, 0, 1
	while i <= #s and w < n - 1 do
		local c = s:match("^[\192-\255][\128-\191]*", i) or s:sub(i, i)
		out[#out + 1] = c
		w = w + 1
		i = i + #c
	end
	return table.concat(out) .. "…"
end

local function age(now, iso)
	if not now or not iso or iso == "" then
		return ""
	end
	local y, mo, d, h, mi, s = iso:match("^(%d+)-(%d+)-(%d+)T(%d+):(%d+):(%d+)")
	if not y then
		return ""
	end
	-- UTC fields -> epoch (days-from-civil), independent of the local zone.
	y, mo, d = tonumber(y), tonumber(mo), tonumber(d)
	if mo <= 2 then
		y = y - 1
	end
	local era = math.floor(y / 400)
	local yoe = y - era * 400
	local doy = math.floor((153 * (mo + (mo > 2 and -3 or 9)) + 2) / 5) + d - 1
	local doe = yoe * 365 + math.floor(yoe / 4) - math.floor(yoe / 100) + doy
	local days = era * 146097 + doe - 719468
	local t = days * 86400 + tonumber(h) * 3600 + tonumber(mi) * 60 + tonumber(s)
	local dt = math.max(0, now - t)
	if dt < 60 then
		return "now"
	elseif dt < 3600 then
		return math.floor(dt / 60) .. "m"
	elseif dt < 86400 then
		return math.floor(dt / 3600) .. "h"
	elseif dt < 86400 * 99 then
		return math.floor(dt / 86400) .. "d"
	end
	return math.floor(dt / 86400 / 7) .. "w"
end
M.age = age

--- Local HH:MM of an ISO UTC timestamp; offset_min shifts it (the dashboard passes
--- the local zone, tests leave it at 0 so goldens do not depend on the machine).
function M.hhmm(iso, offset_min)
	local h, mi = tostring(iso or ""):match("T(%d+):(%d+)")
	if not h then
		return "--:--"
	end
	local t = ((tonumber(h) * 60 + tonumber(mi) + (offset_min or 0)) % 1440)
	return string.format("%02d:%02d", math.floor(t / 60), t % 60)
end

--- Whether a foldable row is folded: an explicit entry wins, else the default.
function M.folded(folds, key, default)
	local v = folds[key]
	if v == nil then
		return default and true or false
	end
	return v and true or false
end

local function lower_has(hay, needle)
	return type(hay) == "string" and hay:lower():find(needle, 1, true) ~= nil
end

--- Rows in display order. opts.folds: key -> true (folded) / false (open); a
--- missing key takes the row's default (subagents and "earlier" folded, the rest
--- open). opts.live: session id -> { state = "busy"|"idle"|"ro" }.
--- opts.filter: case-insensitive text; only matching rows and their ancestors
--- are kept, and folds are ignored. opts.expand: ignore folds, open everything.
--- opts.snippets (default true): show prompt snippets in rewind rows.
--- opts.utc_offset: minutes added to the HH:MM of rewind rows.
--- Every row has key, depth, pkey (key of the parent row), foldable, folded and
--- id (the owning session, what Enter/f act on).
function M.rows(t, opts)
	opts = opts or {}
	local folds, live = opts.folds or {}, opts.live or {}
	local filter = tostring(opts.filter or ""):lower()
	local snippets = opts.snippets ~= false
	local all = {}
	local function emit(row, parent)
		row.parent = parent
		all[#all + 1] = row
		return #all
	end
	local function add_node(n, depth, parent)
		local ghost
		if n.ghost then
			ghost = emit({ kind = "ghost", depth = depth, text = "⑂ from " .. tree.id8(n.ghost.from) .. " (" .. n.ghost.reason .. ")" }, parent)
		end
		local l = live[n.id]
		local title = n.title
		if n.chain then
			title = "↪ (" .. n.chain .. (n.chain_broken and "?" or "") .. ") " .. title
		end
		local me = emit({
			kind = "session",
			id = n.id,
			key = "n:" .. n.id,
			depth = depth,
			title = title,
			state = l and l.state or nil,
			age = age(opts.now, n.ts),
			node = n,
			match = { n.title, n.first or false, n.last or false, n.branch },
		}, parent)
		if ghost then
			all[ghost].follow = me
		end
		for _, c in ipairs(n.children) do
			add_node(c, depth + 1, me)
		end
		for _, b in ipairs(n.branches or {}) do
			local label = "↺ edit " .. M.hhmm(b.ts, opts.utc_offset)
			if snippets and b.snip and b.snip ~= "" then
				label = label .. ' "' .. M.clip(b.snip, 40) .. '"'
			end
			emit({
				kind = "branch", id = n.id, key = "b:" .. n.id .. ":" .. tostring(b.uuid), depth = depth + 1,
				title = label, node = n, match = { b.snip or false },
			}, me)
		end
		if n.agents then
			local g = emit({
				kind = "agents", id = n.id, key = "a:" .. n.id, depth = depth + 1, default_fold = true, node = n,
				title = "» " .. #n.agents .. (#n.agents == 1 and " subagent" or " subagents"),
			}, me)
			for _, a in ipairs(n.agents) do
				local label = "» " .. (a.type ~= "" and a.type or "agent")
				if a.desc ~= "" then
					label = label .. ": " .. a.desc
				end
				emit({
					kind = "agent", id = n.id, key = "x:" .. n.id .. ":" .. a.id, depth = depth + 2, node = n,
					title = label, state = (not a.finished) and "run" or nil, match = { a.type, a.desc },
				}, g)
			end
		end
		if n.earlier then
			local g = emit({
				kind = "earlier", id = n.id, key = "e:" .. n.id, depth = depth + 1, default_fold = true, node = n,
				title = "↪ earlier (" .. #n.earlier .. ")",
			}, me)
			for _, e in ipairs(n.earlier) do
				emit({
					kind = "segment", id = n.id, show_id = e.id, key = "s:" .. n.id .. ":" .. e.id, depth = depth + 2, node = n,
					title = e.title, age = age(opts.now, e.ts), match = { e.title },
				}, g)
			end
		end
	end
	for _, g in ipairs(t.groups) do
		local name = g.name .. (g.decoration and (" " .. g.decoration) or "")
		local gi = emit({ kind = "group", key = "g:" .. g.name, depth = 0, title = name }, nil)
		for _, r in ipairs(g.roots) do
			add_node(r, 1, gi)
		end
	end

	-- Which rows are shown.
	local has_child = {}
	for _, r in ipairs(all) do
		if r.parent then
			has_child[r.parent] = true
		end
	end
	local show = {}
	if filter ~= "" then
		for i, r in ipairs(all) do
			for _, m in ipairs(r.match or {}) do
				if lower_has(m, filter) then
					local j = i
					while j and not show[j] do
						show[j] = true
						j = all[j].parent
					end
					break
				end
			end
		end
		for i, r in ipairs(all) do
			if r.follow and show[r.follow] then
				show[i] = true
			end
		end
	else
		local open = {}
		for i, r in ipairs(all) do
			local foldable = has_child[i] or false
			r.foldable = foldable
			r.folded = foldable and not opts.expand and M.folded(folds, r.key or "", r.default_fold) or false
			open[i] = foldable and not r.folded
			show[i] = r.parent == nil or (show[r.parent] and open[r.parent]) or false
		end
		for i, r in ipairs(all) do
			if r.follow then
				show[i] = show[r.follow]
			end
		end
	end
	local rows, keyof, vis_child = {}, {}, {}
	for i, r in ipairs(all) do
		keyof[i] = r.key
		if show[i] and r.parent then
			vis_child[r.parent] = true
		end
	end
	for i, r in ipairs(all) do
		if show[i] then
			if filter ~= "" then
				r.foldable, r.folded = false, false -- everything shown is open
			end
			r.marker = ((filter == "" and has_child[i]) or vis_child[i]) and (r.folded and "▸" or "▾") or " "
			r.pkey = r.parent and keyof[r.parent] or nil
			r.parent, r.follow, r.match = nil, nil, nil
			rows[#rows + 1] = r
		end
	end
	return rows
end

--- 1-based column of the fold marker (▸/▾) of a row in render.lines.
function M.marker_col(r)
	return r.depth == 0 and 1 or 2 * r.depth
end

local sgr = {
	reset = "\27[0m", bold = "\27[1m", dim = "\27[2m", rev = "\27[7m",
	green = "\27[32m", yellow = "\27[33m", cyan = "\27[36m", magenta = "\27[35m",
}

--- One text line per row. opts: width, color, selected (row index), ids.
function M.lines(rows, opts)
	opts = opts or {}
	local width = opts.width or 40
	local out = {}
	for i, r in ipairs(rows) do
		local indent = r.depth == 0 and "" or (" " .. string.rep("  ", r.depth - 1))
		local text
		local right = ""
		if r.kind == "group" then
			text = indent .. r.marker .. " " .. r.title
		elseif r.kind == "ghost" then
			text = indent .. "  " .. r.text
		else
			local g = r.state and M.glyph[r.state] or " "
			text = indent .. r.marker .. g .. " " .. r.title
			if opts.ids and (r.kind == "session" or r.kind == "segment") then
				text = text .. " [" .. tree.id8(r.show_id or r.id) .. "]"
			end
			if r.state == "ro" then
				right = "RO "
			end
			right = right .. (r.age or "")
		end
		local room = width - (right ~= "" and (M.width(right) + 1) or 0)
		text = M.clip(text, room)
		local pad = width - M.width(text) - M.width(right)
		local line = text .. string.rep(" ", math.max(0, pad)) .. right
		if opts.color then
			local style = ""
			if r.kind == "group" then
				style = sgr.bold .. sgr.cyan
			elseif r.kind == "ghost" then
				style = sgr.dim
			elseif r.state == "busy" then
				style = sgr.yellow
			elseif r.state == "ro" or r.state == "run" or r.kind == "agent" or r.kind == "agents" or r.kind == "earlier" or r.kind == "segment" then
				style = sgr.dim
			elseif r.kind == "branch" then
				style = sgr.magenta
			end
			if opts.selected == i then
				style = style .. sgr.rev
			end
			if style ~= "" then
				line = style .. line .. sgr.reset
			end
		end
		out[i] = line
	end
	return out
end

return M
