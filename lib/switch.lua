-- Switching to a session: focus its live pane, refuse one that lives outside
-- Rex, or resume a dead one: in place (`/resume <id>` typed into an idle Claude
-- pane of the same project) when that is safe, else `claude --resume <id>` in
-- a split.
local dir = debug.getinfo(1, "S").source:match("^@?(.*/)") or "./"
local sys = dofile(dir .. "sys.lua")
local live_mod = dofile(dir .. "live.lua")
local guard = dofile(dir .. "guard.lua")

local M = {}

local terminal = "com.superlogical.terminal"
local claude_path

--- Resolved once, through a login shell (the dashboard's own PATH is thin).
function M.claude()
	if claude_path ~= nil then
		return claude_path or nil
	end
	local shell = os.getenv("SHELL")
	if not shell or shell == "" then
		shell = "/bin/sh"
	end
	local r = sys.exec({ shell, "-lc", "command -v claude" }, { timeout = 10 })
	-- Login shells may print noise first; take the last line that is an absolute path.
	local found
	for line in ((r and r.ok and r.stdout) or ""):gmatch("[^\n]+") do
		local l = line:gsub("%s+$", "")
		if l:sub(1, 1) == "/" and l:match("claude$") then
			found = l
		end
	end
	claude_path = found or false
	return claude_path or nil
end

--- Canonical path (symlinks resolved), or the input when it cannot be resolved.
function M.realpath(path)
	if not path or path == "" then
		return nil
	end
	local r = sys.exec({ "/bin/sh", "-c", 'cd "$1" 2>/dev/null && pwd -P', "sh", path }, { timeout = 5 })
	local out = r and r.ok and (r.stdout or ""):gsub("%s+$", "") or ""
	return out ~= "" and out or path
end

--- Decides how to open `selected` (summary { id, last_cwd }). Pure.
--- live: sessionId -> live entry (pid, status, cwd, block_id, window_id, ...).
--- ws: { window_id, last_work_block } of the dashboard's window.
--- opts.realpath: path -> canonical path (default: identity).
--- Returns { action = "focus"|"refuse"|"inplace"|"split", reason, block, id }
--- where block/id (inplace, focus) name the target pane and its session.
function M.plan(selected, live, ws, opts)
	local realpath = (opts and opts.realpath) or function(p)
		return p
	end
	live = live or {}
	ws = ws or {}
	local l = live[selected.id]
	if l and l.block_id then
		return { action = "focus", reason = "live in Rex", block = l.block_id, id = selected.id }
	elseif l then
		return { action = "refuse", reason = "live outside Rex" }
	end
	-- Claude panes of this window (a Rex window is a tab), by block.
	local by_block, count, only = {}, 0, nil
	for id, e in pairs(live) do
		if e.block_id and e.window_id ~= nil and e.window_id == ws.window_id and e.kind ~= "bg" then
			by_block[e.block_id] = id
			count = count + 1
			only = e.block_id
		end
	end
	local block
	if ws.last_work_block and by_block[ws.last_work_block] then
		block = ws.last_work_block
	elseif count == 1 then
		block = only
	elseif count == 0 then
		return { action = "split", reason = "no claude pane" }
	else
		return { action = "split", reason = "several claude panes" }
	end
	local tid = by_block[block]
	local t = live[tid]
	if tid == selected.id then
		return { action = "split", reason = "already this session" }
	elseif t.status ~= "idle" then
		return { action = "split", reason = "busy" }
	end
	local a, b = realpath(t.cwd), realpath(selected.last_cwd)
	if not a or not b or a ~= b then
		return { action = "split", reason = "other project" }
	end
	return { action = "inplace", reason = "idle, same project", block = block, id = tid }
end

--- Re-check right before typing, against a fresh read of sessions/<pid>.json
--- and of the pane (probe = { records = program_status records, screen = text }):
--- the target is still the same Claude, at a plain input prompt (guard.lua),
--- and the selected session is not live. Returns true, or false and a reason.
function M.still_safe(plan, selected, fresh, live, realpath, probe)
	local f = fresh[plan.id]
	local was = live[plan.id]
	if fresh[selected.id] then
		return false, "session went live"
	elseif not f or not was or f.pid ~= was.pid then
		return false, "pane changed"
	elseif f.status ~= "idle" then
		return false, "busy"
	elseif realpath(f.cwd) ~= realpath(selected.last_cwd) then
		return false, "other project"
	end
	if not probe then
		return false, "pane not inspected"
	end
	local ok, why = guard.at_prompt({
		pid = f.pid,
		status = f.status,
		waiting_for = f.waiting_for,
		records = probe.records,
		screen = probe.screen,
	})
	if not ok then
		return false, "not at a plain prompt (" .. why .. ")"
	end
	return true
end

--- Reads what Rex knows about a pane: program_status records and the screen.
--- Any failure leaves the field nil (which the guard treats as unsafe).
local function read_probe(rex_session, block)
	local probe = {}
	local ps = rex.block.call(terminal, "program_status", { session_id = rex_session, block_id = block })
	probe.records = ps and ps.records
	local f = rex.block.call(terminal, "format", { session_id = rex_session, block_id = block, trim = true })
	probe.screen = f and f.content
	return probe
end
M._read_probe = read_probe

-- Clears a draft in Claude's input box (also a multi-line one, wherever the
-- cursor is): end of line, kill forward (joins the lines below), then kill back
-- (joins the lines above). Ctrl-E/K/U are no-ops on an empty box. Esc is not
-- used: it can interrupt a turn or open the rewind menu.
local function clear_input_keys()
	return "\5" .. string.rep("\11", 20) .. string.rep("\21", 20)
end
M._clear_keys = clear_input_keys

local function write(rex_session, block, data)
	local _, err = rex.block.call(terminal, "write", { session_id = rex_session, block_id = block, data = data })
	return err
end

local function focus(session, block)
	local _, err = rex.call("session.focus_block", { session_id = session, block_id = block })
	return err
end

--- argv of the split's program: claude --resume <id> [--fork-session].
function M.split_command(claude, id, fork)
	local cmd = { claude, "--resume", id }
	if fork then
		cmd[#cmd + 1] = "--fork-session"
	end
	return cmd
end

local function open_split(ctx, target, fork)
	local cwd = target.last_cwd
	if not cwd or not sys.is_dir(cwd) then
		return "cwd is missing: " .. tostring(cwd), true
	end
	local claude = M.claude()
	if not claude then
		return "claude not found in login shell PATH", true
	end
	local layout = {
		block = {
			flavor = terminal .. ".shell",
			label = (fork and "fork " or "claude ") .. tostring(target.id):sub(1, 8),
			options = { command = M.split_command(claude, target.id, fork), cwd = cwd },
		},
	}
	local res, err
	if ctx.anchor then
		res, err = rex.call("session.new_split", {
			session_id = ctx.session_id,
			anchor_id = ctx.anchor,
			direction = "horizontal",
			side = "after",
			focus = true,
			layout = layout,
		})
	else
		res, err = rex.call("session.new_window", { session_id = ctx.session_id, layout = layout })
	end
	if err ~= nil then
		return "resume failed: " .. tostring(err), true
	end
	return (fork and "forked in " or "resumed in ") .. cwd, false, res and res.block_ids and res.block_ids[1]
end

--- Always a split running `claude --resume <id> --fork-session` in the
--- session's latest cwd; fine for a live session too (the original is not
--- touched). target: summary { id, last_cwd }.
function M.fork(ctx, target)
	return open_split(ctx, target, true)
end

--- ctx: { session_id (Rex session of the dashboard), window_id, anchor (last work
--- block) }. target: summary { id, last_cwd }. live: the whole live map.
--- opts.split = true always opens a split. Returns a status message, whether
--- it is an error, and (when something was opened or focused) the target
--- block and its Rex session id.
function M.activate(ctx, target, live, opts)
	opts = opts or {}
	live = live or {}
	local l = live[target.id]
	if l and l.block_id then
		local err = focus(l.rex_session_id or ctx.session_id, l.block_id)
		if err ~= nil then
			return "cannot focus pane: " .. tostring(err), true
		end
		return "focused live session", false, l.block_id, l.rex_session_id or ctx.session_id
	elseif l then
		return "live outside Rex (pid " .. tostring(l.pid) .. ") - read-only", true
	end
	local note = ""
	if not opts.split then
		local plan = M.plan(target, live, { window_id = ctx.window_id, last_work_block = ctx.anchor }, { realpath = M.realpath })
		if plan.action == "inplace" then
			local was = live[plan.id]
			local fresh = (opts.read_live or live_mod.read)({})
			local rs = was.rex_session_id or ctx.session_id
			local probe = (opts.read_probe or read_probe)(rs, plan.block)
			local safe, why = M.still_safe(plan, target, fresh, live, M.realpath, probe)
			if safe then
				local err = write(rs, plan.block, clear_input_keys())
				if err ~= nil then
					return "in-pane resume failed: " .. tostring(err), true
				end
				rex.sleep(0.2)
				-- Look again right before the text that ends in Enter.
				local fresh2 = (opts.read_live or live_mod.read)({})
				local probe2 = (opts.read_probe or read_probe)(rs, plan.block)
				local safe2, why2 = M.still_safe(plan, target, fresh2, live, M.realpath, probe2)
				if not safe2 then
					local msg, is_err, block = open_split(ctx, target)
					if is_err then
						return msg, true
					end
					return why2 .. " -> opened split", false, block, ctx.session_id
				end
				err = write(rs, plan.block, "/resume " .. target.id .. "\r")
				if err ~= nil then
					return "in-pane resume failed: " .. tostring(err), true
				end
				focus(rs, plan.block)
				-- Confirm through sessions/<pid>.json (at most ~3 s).
				for _ = 1, 15 do
					rex.sleep(0.2)
					local now = (opts.read_live or live_mod.read)({})
					if now[target.id] then
						return "resumed in pane", false, plan.block, rs
					end
				end
				return "sent /resume to pane (unconfirmed)", false, plan.block, rs
			end
			note = why .. " -> "
		else
			note = plan.reason .. " -> "
		end
	end
	local msg, is_err, block = open_split(ctx, target)
	if is_err or note == "" then
		return msg, is_err, block, ctx.session_id
	end
	return note .. "opened split", false, block, ctx.session_id
end

return M
