-- Load from ~/.config/rex/init.lua:
--     dofile(os.getenv("HOME") .. "/.config/rex/extensions/rex-session-tree/init.lua")
-- (or from wherever the extension lives; the folder is taken from this path).
-- Registers the dashboard: action rex_session_tree_dashboard, key cmd+shift+j
-- (global REX_SESSION_TREE_DASHBOARD_KEY to use another one).
-- The old sidebar and watcher are gone; REX_SESSION_TREE_WATCHER and
-- REX_SESSION_TREE_KEY are ignored.
local src = debug.getinfo(1, "S").source:match("^@?(.*)$") or ""
local dir = src:match("^(.*/)[^/]*$") or "./"
local home = os.getenv("HOME") or ""
local rex_binary = home
	.. "/Library/Application Support/com.superlogical.rex/RexServer/Versions/Current/Rex Server.app/Contents/MacOS/rex"
local dash_open = dofile(dir .. "lib/dash_open.lua")

rex.action({
	name = "rex_session_tree_dashboard",
	title = "Session Tree Dashboard",
	description = "Shows the Claude Code sessions of the focused pane's repo in a floating tree and opens the one you pick. Docked into the layout it follows the focused pane. Run again to close (a docked one: focus, then close).",
	category = "Claude Code",
	keywords = "claude sessions tree dashboard float dock resume",
	run = function(ctx)
		return dash_open.run(ctx, dir, rex_binary)
	end,
})

rex.bind(rawget(_G, "REX_SESSION_TREE_DASHBOARD_KEY") or "cmd+shift+j", "rex_session_tree_dashboard")
