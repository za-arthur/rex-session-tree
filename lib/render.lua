-- PURE: tree + folds + width -> lines (+ a row per line, the hit map).
-- Glyphs: ● busy, ○ idle, ◌ live outside Rex (read-only, marked RO).
local tree_mod_dir = debug.getinfo(1, "S").source:match("^@?(.*/)") or "./"
local tree = dofile(tree_mod_dir .. "tree.lua")

local M = {}

M.glyph = { busy = "●", idle = "○", ro = "◌" }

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

--- Rows in display order. opts.folds: set of "g:<branch name>" / "n:<id>";
--- opts.live: session id -> { state = "busy"|"idle"|"ro" }.
function M.rows(t, opts)
	opts = opts or {}
	local folds, live = opts.folds or {}, opts.live or {}
	local rows = {}
	local function add_node(n, depth)
		if n.ghost then
			rows[#rows + 1] = { kind = "ghost", depth = depth, text = "⑂ from " .. tree.id8(n.ghost.from) .. " (" .. n.ghost.reason .. ")" }
		end
		local l = live[n.id]
		local folded = folds["n:" .. n.id]
		rows[#rows + 1] = {
			kind = "session",
			id = n.id,
			key = "n:" .. n.id,
			depth = depth,
			title = n.title,
			state = l and l.state or nil,
			marker = #n.children > 0 and (folded and "▸" or "▾") or " ",
			age = age(opts.now, n.ts),
			node = n,
		}
		if not folded then
			for _, c in ipairs(n.children) do
				add_node(c, depth + 1)
			end
		end
	end
	for _, g in ipairs(t.groups) do
		local folded = folds["g:" .. g.name]
		local name = g.name .. (g.decoration and (" " .. g.decoration) or "")
		rows[#rows + 1] = { kind = "group", key = "g:" .. g.name, depth = 0, title = name, marker = folded and "▸" or "▾" }
		if not folded then
			for _, r in ipairs(g.roots) do
				add_node(r, 1)
			end
		end
	end
	return rows
end

local sgr = {
	reset = "\27[0m", bold = "\27[1m", dim = "\27[2m", rev = "\27[7m",
	green = "\27[32m", yellow = "\27[33m", cyan = "\27[36m",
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
			if opts.ids then
				text = text .. " [" .. tree.id8(r.id) .. "]"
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
			elseif r.state == "ro" then
				style = sgr.dim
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
