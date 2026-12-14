-- Opens the dashboard float for the screenshot demo (tools/demo.sh), the same
-- path as the action but with extra dashboard arguments.
--   rex do tools/demo_open.lua session=<id> block=<origin block> rex=<rex binary> claude_dir=<dir> state=<dir>
-- Runs once and exits (a short script, no waiting).
local dir = debug.getinfo(1, "S").source:match("^@?(.*/)") or "./"
local root = dir .. "../"
local dash_open = dofile(root .. "lib/dash_open.lua")
local a = rex.args
local extra = { "claude_dir=" .. a.claude_dir, "state=" .. a.state }
if a.debug then
	extra[#extra + 1] = "debug=1" -- timings in <state>/dashboard-debug.log
end
local res = dash_open.run({ session_id = a.session, block_id = a.block }, root, a.rex, extra)
print(res)
