-- PURE: selection and fold moves over render rows (no I/O). Folds are kept in
-- memory only: key -> true (folded) / false (open); a missing key means the
-- row's default (see render.rows).
local M = {}

--- Index of the next selectable row (not a ghost) from `sel` in `step`
--- direction, or `sel` when there is none.
function M.move(rows, sel, step)
	local i = sel
	repeat
		i = i + step
	until i < 1 or i > #rows or rows[i].kind ~= "ghost"
	if i >= 1 and i <= #rows then
		return i
	end
	return sel
end

function M.top(rows)
	for i, r in ipairs(rows) do
		if r.kind ~= "ghost" then
			return i
		end
	end
	return 1
end

function M.bottom(rows)
	for i = #rows, 1, -1 do
		if rows[i].kind ~= "ghost" then
			return i
		end
	end
	return 1
end

--- Space, and Enter on a group row. Returns true when something changed.
function M.toggle(rows, sel, folds)
	local r = rows[sel]
	if r and r.foldable then
		folds[r.key] = not r.folded
		return true
	end
	return false
end

--- `h`: fold an open row; on a leaf or an already folded row jump to the
--- parent. Returns the new selection.
function M.fold(rows, sel, folds)
	local r = rows[sel]
	if not r then
		return sel
	end
	if r.foldable and not r.folded then
		folds[r.key] = true
		return sel
	end
	if r.pkey then
		for i = sel - 1, 1, -1 do
			if rows[i].key == r.pkey then
				return i
			end
		end
	end
	return sel
end

--- `l`: unfold a folded row. Returns true when something changed.
function M.unfold(rows, sel, folds)
	local r = rows[sel]
	if r and r.foldable and r.folded then
		folds[r.key] = false
		return true
	end
	return false
end

--- Filter text editing: returns the new text for a typed key ("\127" and "\8"
--- delete the last character; control characters are ignored).
function M.edit(text, k)
	if k == "\127" or k == "\8" then
		return (text:gsub("[^\128-\191][\128-\191]*$", ""))
	elseif #k >= 1 and k:byte(1) >= 32 and k:byte(1) ~= 127 then
		return text .. k
	end
	return text
end

return M
