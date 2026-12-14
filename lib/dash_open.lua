-- The dashboard action: opens the floating dashboard over the focused tab. When
-- the tab already has one, it is a toggle (dash.toggle_plan): a floating
-- dashboard is closed; a docked (tiled) one is focused when it is not focused,
-- else closed. Runs in the action's process; the dashboard itself is
-- dashboard.lua, started by `rex do` inside the float.
local dir = debug.getinfo(1, "S").source:match("^@?(.*/)") or "./"
local dash = dofile(dir .. "dash.lua")

local M = {}
local terminal = "com.superlogical.terminal"

--- ctx: the action context (session_id, block_id). root: the extension folder.
--- rex_binary: path of the rex CLI. Returns "opened", "closed" or "focused".
function M.run(ctx, root, rex_binary, extra)
	if not ctx.session_id then
		error("no session to open the dashboard in", 0)
	end
	local view, verr = rex.call("session.view", { session_id = ctx.session_id })
	if verr ~= nil or not view then
		error("session.view failed: " .. tostring(verr), 0)
	end
	-- The tab of the pane the action came from, else the active tab.
	local window
	for _, w in ipairs(view.windows or {}) do
		for _, layer in ipairs(w.layers or {}) do
			for _, b in ipairs(layer.blocks or {}) do
				if ctx.block_id and b.block_id == ctx.block_id then
					window = w
				end
			end
		end
	end
	if not window then
		for _, w in ipairs(view.windows or {}) do
			if w.window_id == view.active_window_id then
				window = w
			end
		end
	end
	if not window then
		error("no window to open the dashboard in", 0)
	end
	local plan = dash.toggle_plan(window)
	if plan.action == "close_layer" then
		local _, err = rex.call("session.close_layer", { session_id = ctx.session_id, layer_id = plan.layer_id })
		if err ~= nil then
			error("closing the dashboard: " .. tostring(err), 0)
		end
		return "closed"
	elseif plan.action == "close_block" then
		local _, err = rex.call("block.close", { session_id = ctx.session_id, block_id = plan.block_id })
		if err ~= nil then
			error("closing the dashboard: " .. tostring(err), 0)
		end
		return "closed"
	elseif plan.action == "focus" then
		local _, err = rex.call("session.focus_block", { session_id = ctx.session_id, block_id = plan.block_id })
		if err ~= nil then
			error("focusing the dashboard: " .. tostring(err), 0)
		end
		return "focused"
	end
	local origin = dash.pick_origin(window, window.focused_block_id or ctx.block_id)
	if not origin then
		error("no terminal pane in this tab", 0)
	end
	-- Size: the window's cells come from one pane's cells and its share of the window.
	local bounds = { 0.2, 0.15, 0.6, 0.7 }
	local size = rex.block.call(terminal, "size", { session_id = ctx.session_id, block_id = origin })
	local rect
	for _, layer in ipairs(window.layers or {}) do
		rect = rect or dash.find_rect(layer.layout, origin)
	end
	local cols, rows = dash.window_cells(size, rect)
	if cols and rows then
		bounds = dash.bounds(cols, rows, dash.WANT_COLS, dash.WANT_ROWS)
	end
	local res, err = rex.call("session.new_layer", {
		session_id = ctx.session_id,
		window_id = window.window_id,
		bounds = bounds,
		focus = true,
		layout = {
			block = {
				flavor = terminal .. ".shell",
				label = dash.LABEL,
				options = {
					command = {
						rex_binary,
						"--autostart=false",
						"do",
						root .. "dashboard.lua",
						"session=" .. ctx.session_id,
						"window=" .. window.window_id,
						"origin=" .. origin,
						(unpack or table.unpack)(extra or {}),
					},
					shell = "none",
				},
			},
		},
	})
	if err ~= nil or not res then
		error("opening the dashboard: " .. tostring(err), 0)
	end
	return "opened"
end

return M
