-- Load from ~/.config/rex/init.lua:
--     dofile(os.getenv("HOME") .. "/.config/rex/extensions/rex-session-tree/init.lua")
-- Registers two modes:
--   * the sidebar (action rex_session_tree_toggle, cmd+shift+e), fed by
--     watcher.lua, which this file starts (one per server);
--   * the floating dashboard (action rex_session_tree_dashboard, cmd+shift+j),
--     which needs no watcher.
-- Globals to set before loading: REX_SESSION_TREE_KEY / REX_SESSION_TREE_DASHBOARD_KEY
-- (other keys), REX_SESSION_TREE_WATCHER = false (no watcher, no sidebar).
local dir = debug.getinfo(1, "S").source:match("^@?(.*/)") or "./"
local home = os.getenv("HOME") or ""
local rex_binary = home
	.. "/Library/Application Support/com.superlogical.rex/RexServer/Versions/Current/Rex Server.app/Contents/MacOS/rex"
local toggle = dofile(dir .. "lib/toggle.lua")
local dash_open = dofile(dir .. "lib/dash_open.lua")
local with_watcher = rawget(_G, "REX_SESSION_TREE_WATCHER") ~= false

-- The server runs this file at start and only accepts connections once it is
-- done, so the retries cover a server that isn't listening yet.
if with_watcher then
	rex.exec.start({
		"/bin/sh",
		"-c",
		'mkdir -p ~/.config/rex/state/rex-session-tree; for i in 1 2 3 4 5 6 7 8 9 10; do "$@" && break; sleep 1; done 2>>~/.config/rex/state/rex-session-tree/watcher.log',
		"sh",
		rex_binary,
		"--autostart=false",
		"do",
		"--all",
		dir .. "watcher.lua",
	}, { detach = true, stdout = false, stderr = false })

	rex.action({
		name = "rex_session_tree_toggle",
		title = "Toggle Session Tree Sidebar",
		category = "Claude Code",
		run = function(ctx)
			if not ctx.session_id then
				error("no session to toggle the sidebar for", 0)
			end
			toggle.request(ctx.session_id, ctx.block_id)
		end,
	})

	rex.bind(rawget(_G, "REX_SESSION_TREE_KEY") or "cmd+shift+e", "rex_session_tree_toggle")
end

rex.action({
	name = "rex_session_tree_dashboard",
	title = "Session Tree Dashboard (float)",
	description = "Shows the Claude Code sessions of the focused pane's repo in a floating tree and opens the one you pick. Needs no watcher.",
	category = "Claude Code",
	keywords = "claude sessions tree dashboard float resume",
	run = function(ctx)
		return dash_open.run(ctx, dir, rex_binary)
	end,
})

rex.bind(rawget(_G, "REX_SESSION_TREE_DASHBOARD_KEY") or "cmd+shift+j", "rex_session_tree_dashboard")
