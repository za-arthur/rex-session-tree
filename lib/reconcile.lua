-- Pure helpers for the watcher's periodic reconcile, so that nothing depends on
-- a session_created / window_created event arriving in the right order.
local M = {}

--- Session ids from a session_created event, whichever shape it has:
--- payload.session.session_id, or session_id directly.
function M.event_session_id(ev, ctx)
	if type(ev) == "table" then
		if type(ev.session) == "table" and ev.session.session_id then
			return ev.session.session_id
		elseif ev.session_id then
			return ev.session_id
		end
	end
	return type(ctx) == "table" and ctx.session_id or nil
end

--- listed: array of { session_id }. attached: set session_id -> true.
--- Returns the session ids not attached yet (in list order).
function M.unattached(listed, attached)
	local out = {}
	for _, s in ipairs(listed or {}) do
		if s.session_id and not attached[s.session_id] then
			out[#out + 1] = s.session_id
		end
	end
	return out
end

--- blocks: block id -> { session_id, window_id }. Returns the set (as a sorted
--- array) of session ids that have a block with no window yet.
function M.sessions_missing_windows(blocks)
	local set, out = {}, {}
	for _, b in pairs(blocks) do
		if b.window_id == nil and b.session_id and not set[b.session_id] then
			set[b.session_id] = true
			out[#out + 1] = b.session_id
		end
	end
	table.sort(out)
	return out
end

return M
