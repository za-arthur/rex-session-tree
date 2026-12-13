-- PURE. Which Rex terminal block runs which pids, kept up to date from events
-- instead of polling every pane. Blocks come from session.view (through
-- dash.terminal_blocks) and from terminal.process_changed events; pids come
-- from `process` results and the same events.
--   blocks[block_id] = { session_id, window_id, pids = set, probed = bool }
-- gen moves whenever something a reader could see changed.
local M = {}
M.__index = M

function M.new()
	return setmetatable({ blocks = {}, gen = 0 }, M)
end

local function same_set(a, b)
	for k in pairs(a) do
		if not b[k] then
			return false
		end
	end
	for k in pairs(b) do
		if not a[k] then
			return false
		end
	end
	return true
end

--- The pids of a foreground process and its ancestors (a `process` result or a
--- process_changed event) as a set.
function M.pid_set(foreground, ancestors)
	local set = {}
	if type(foreground) == "table" and foreground.pid then
		set[foreground.pid] = true
	end
	for _, a in ipairs(type(ancestors) == "table" and ancestors or {}) do
		if a.pid then
			set[a.pid] = true
		end
	end
	return set
end

--- entries: dash.terminal_blocks(view, session_id) = all the terminal blocks of
--- one session now. New blocks are added (probed = false: their pids are
--- unknown), known ones keep their pids, blocks of that session missing from
--- the list are dropped. Returns the block ids that still need a probe.
function M:set_session(session_id, entries)
	local keep, need = {}, {}
	for _, e in ipairs(entries) do
		keep[e.block_id] = true
		local b = self.blocks[e.block_id]
		if not b then
			b = { session_id = session_id, window_id = e.window_id, pids = {}, probed = false }
			self.blocks[e.block_id] = b
			self.gen = self.gen + 1
		elseif b.window_id ~= e.window_id or b.session_id ~= session_id then
			b.window_id, b.session_id = e.window_id, session_id
			self.gen = self.gen + 1
		end
		if not b.probed then
			need[#need + 1] = e.block_id
		end
	end
	for id, b in pairs(self.blocks) do
		if b.session_id == session_id and not keep[id] then
			self.blocks[id] = nil
			self.gen = self.gen + 1
		end
	end
	return need
end

--- New pids of a block (a `process` result or an event). Returns "unknown" when
--- the block is not known (its session's view should be re-read), else true
--- when the pids changed, false when not.
function M:on_process(block_id, session_id, foreground, ancestors)
	local set = M.pid_set(foreground, ancestors)
	local b = self.blocks[block_id]
	if not b then
		if not session_id then
			return false
		end
		-- Not placed in a window yet (or a sidebar/dashboard): kept so that the pids
		-- are right once the view names the block; the view drops it if it is not ours.
		self.blocks[block_id] = { session_id = session_id, pids = set, probed = true }
		self.gen = self.gen + 1
		return "unknown"
	end
	b.probed = true
	if same_set(b.pids, set) then
		return false
	end
	b.pids = set
	self.gen = self.gen + 1
	return true
end

function M:on_closed(block_id)
	if self.blocks[block_id] then
		self.blocks[block_id] = nil
		self.gen = self.gen + 1
		return true
	end
	return false
end

function M:drop_session(session_id)
	local any = false
	for id, b in pairs(self.blocks) do
		if b.session_id == session_id then
			self.blocks[id] = nil
			any = true
		end
	end
	if any then
		self.gen = self.gen + 1
	end
	return any
end

--- Ids of the sessions that have a block with no window yet.
function M:missing_windows()
	local set, out = {}, {}
	for _, b in pairs(self.blocks) do
		if b.window_id == nil and b.session_id and not set[b.session_id] then
			set[b.session_id] = true
			out[#out + 1] = b.session_id
		end
	end
	table.sort(out)
	return out
end

return M
