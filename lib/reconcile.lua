-- Pure helpers for the dashboard's periodic reconcile, so that nothing depends on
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

return M
