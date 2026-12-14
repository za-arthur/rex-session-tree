-- PURE: the inline info box (`p`) and the key help (`?`), as lines that fit a
-- given width (28 to 40 columns in the dashboard): values wrap, long ones clip.
local dir = debug.getinfo(1, "S").source:match("^@?(.*/)") or "./"
local render = dofile(dir .. "render.lua")
local tree = dofile(dir .. "tree.lua")

local M = {}

local function rule(name, width)
	return "─ " .. name .. " " .. string.rep("─", math.max(0, width - #name - 3))
end

local function stamp(iso, offset)
	local d = tostring(iso or ""):match("^(%d+%-%d+%-%d+)")
	if not d then
		return "-"
	end
	return d .. " " .. render.hhmm(iso, offset)
end

--- Splits "label value" into lines of at most `width`: the label on the first
--- line, continuation lines indented by it; at most `max_lines` (last clipped).
local function field(out, label, value, width, max_lines)
	value = tostring(value or "")
	if value == "" then
		value = "-"
	end
	label = label .. string.rep(" ", 6 - #label)
	local pad = #label + 1
	local room = math.max(4, width - pad)
	local chars = {}
	for c in value:gmatch("[%z\1-\127\194-\244][\128-\191]*") do
		chars[#chars + 1] = c
	end
	local lines, i = {}, 1
	while i <= #chars and #lines < max_lines do
		while chars[i] == " " and i < #chars do
			i = i + 1
		end
		local last = #lines == max_lines - 1
		local take = math.min(room, #chars - i + 1)
		local next_i = i + take
		-- Break at the last space that fits, unless this is the last line or
		-- the word alone is wider than the room (paths, ids): then hard-break.
		if not last and next_i <= #chars and chars[next_i] ~= " " then
			for j = i + take - 1, i + 1, -1 do
				if chars[j] == " " then
					take = j - i
					next_i = j + 1
					break
				end
			end
		end
		local piece = table.concat(chars, "", i, i + take - 1)
		if last and i + take - 1 < #chars then
			piece = table.concat(chars, "", i, i + take - 2) .. "…"
		end
		lines[#lines + 1] = (piece:gsub(" +$", ""))
		i = next_i
	end
	if #lines == 0 then
		lines[1] = value
	end
	for k, l in ipairs(lines) do
		out[#out + 1] = (k == 1 and (label .. " ") or string.rep(" ", pad)) .. l
	end
end

--- node: a tree node (render row .node). opts: width, state (live state),
--- utc_offset.
function M.lines(node, opts)
	opts = opts or {}
	local width = opts.width or 32
	local out = { rule("info", width) }
	if not node then
		out[#out + 1] = "(no session selected)"
		return out
	end
	local live = ({ busy = "busy", idle = "idle", ro = "live outside Rex (RO)" })[opts.state or ""] or "not running"
	field(out, "id", tree.id8(node.id), width, 1)
	field(out, "title", node.title, width, 2)
	field(out, "cwd", node.cwd, width, 3)
	field(out, "branch", node.branch, width, 2)
	field(out, "start", stamp(node.first_ts, opts.utc_offset), width, 1)
	field(out, "end", stamp(node.ts, opts.utc_offset), width, 1)
	field(out, "msgs", node.msgs, width, 1)
	field(out, "live", live, width, 2)
	field(out, "first>", node.first, width, 2)
	field(out, "last>", node.last, width, 2)
	for i, l in ipairs(out) do
		out[i] = render.clip(l, width)
	end
	return out
end

local help = {
	{ "j/k ↑/↓", "move" },
	{ "g / G", "top / bottom" },
	{ "Enter", "open session" },
	{ "o", "open in a split" },
	{ "f", "fork in a split" },
	{ "h / ←", "fold, or to parent" },
	{ "l / →", "unfold" },
	{ "Space", "toggle fold" },
	{ "p", "info box" },
	{ "/", "filter (Enter ok, Esc off)" },
	{ "r", "rescan" },
	{ "?", "this help" },
	{ "q", "close" },
}

M.help = help
M.rule = rule

--- entries: { { key, text } ... } (default: the full list).
function M.help_lines(width, entries)
	local out = { rule("keys", width) }
	for _, h in ipairs(entries or help) do
		out[#out + 1] = render.clip(string.format("%-8s %s", h[1], h[2]), width)
	end
	return out
end

--- Footer hint for the width: compact (with ? for help) when narrow.
function M.footer_hint(width)
	if width >= 64 then
		return "j/k move  Enter open  o split  f fork  h/l fold  p info  / find  ? help  q hide"
	elseif width >= 44 then
		return "j/k move  Enter open  f fork  p info  / find  ? help"
	end
	return "↵ open  f fork  / find  ? help"
end

--- Footer while a filter is typed or set.
function M.filter_footer(text, typing, width)
	local s = "/" .. text .. (typing and "▏" or "")
	if typing then
		local hint = "  Esc clear"
		if render.width(s) + render.width(hint) <= width then
			s = s .. hint
		end
	end
	return render.clip(s, width)
end

--- Greedy word wrap into at most `max` lines (the last one clipped).
function M.wrap(text, width, max)
	local lines, cur = {}, ""
	for word in tostring(text):gmatch("%S+") do
		if cur == "" then
			cur = word
		elseif render.width(cur) + 1 + render.width(word) <= width then
			cur = cur .. " " .. word
		else
			lines[#lines + 1] = cur
			cur = word
		end
	end
	if cur ~= "" then
		lines[#lines + 1] = cur
	end
	local out = {}
	for i = 1, math.min(#lines, max) do
		out[i] = render.clip(lines[i], width)
	end
	if #lines > max then
		out[max] = render.clip(lines[max] .. "…", width)
	end
	return out
end

return M
