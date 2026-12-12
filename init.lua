-- Load from ~/.config/rex/init.lua:
--     dofile(os.getenv("HOME") .. "/.config/rex/extensions/rex-session-tree/init.lua")
-- Starts watcher.lua (one per server) and registers the toggle action and key.
-- Set REX_SESSION_TREE_KEY before loading to use another key.
local dir = debug.getinfo(1, "S").source:match("^@?(.*/)") or "./"
local home = os.getenv("HOME") or ""
local rex_binary = home
	.. "/Library/Application Support/com.superlogical.rex/RexServer/Versions/Current/Rex Server.app/Contents/MacOS/rex"
local toggle = dofile(dir .. "lib/toggle.lua")

-- The server runs this file at start and only accepts connections once it is
-- done, so the retries cover a server that isn't listening yet.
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
