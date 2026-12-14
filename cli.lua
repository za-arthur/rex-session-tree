-- Headless tree printer.
--   luajit cli.lua repo=/path/to/repo [json=1] [ids=1] [--claude-dir DIR] [--no-git] [--now ISO]
--                  [width=N] [expand=1] [filter=TEXT] [snippets=1]
-- Rewind rows show prompt snippets only with snippets=1 (times are UTC here).
--   rex do cli.lua repo=/path/to/repo
-- --no-git maps cwd -> repo with DIR/repo-map.json instead of asking git
-- (fixtures); unmapped cwds are "cwd:<path>".
local dir = debug.getinfo(1, "S").source:match("^@?(.*/)") or "./"
local sys = dofile(dir .. "lib/sys.lua")
local json = dofile(dir .. "lib/json.lua")
local index = dofile(dir .. "lib/index.lua")
local repo = dofile(dir .. "lib/repo.lua")
local tree = dofile(dir .. "lib/tree.lua")
local render = dofile(dir .. "lib/render.lua")

local function parse_args()
	local a = {}
	if rawget(_G, "rex") and rex.args and next(rex.args) ~= nil then
		for k, v in pairs(rex.args) do
			a[tostring(k)] = v
		end
		return a
	end
	local list = rawget(_G, "arg") or {}
	local i = 1
	while list[i] do
		local t = list[i]
		local k, v = t:match("^%-%-([%w%-]+)=(.*)$")
		if not k then
			k = t:match("^%-%-([%w%-]+)$")
			if k then
				if k ~= "no-git" and list[i + 1] then
					v = list[i + 1]
					i = i + 1
				else
					v = true
				end
			end
		end
		if not k then
			k, v = t:match("^([%w%-]+)=(.*)$")
		end
		if k then
			a[k:gsub("%-", "_")] = v
		end
		i = i + 1
	end
	return a
end

local function iso_to_epoch(iso)
	local y, mo, d, h, mi, s = tostring(iso):match("^(%d+)-(%d+)-(%d+)T(%d+):(%d+):(%d+)")
	if not y then
		return nil
	end
	y, mo, d = tonumber(y), tonumber(mo), tonumber(d)
	if mo <= 2 then
		y = y - 1
	end
	local era = math.floor(y / 400)
	local yoe = y - era * 400
	local doy = math.floor((153 * (mo + (mo > 2 and -3 or 9)) + 2) / 5) + d - 1
	local doe = yoe * 365 + math.floor(yoe / 4) - math.floor(yoe / 100) + doy
	return (era * 146097 + doe - 719468) * 86400 + tonumber(h) * 3600 + tonumber(mi) * 60 + tonumber(s)
end

local function main()
	local a = parse_args()
	local target = a.repo
	if not target or target == "" then
		return "usage: cli.lua repo=PATH [json=1] [ids=1] [--claude-dir DIR] [--no-git] [--now ISO]"
	end
	local claude_dir = a.claude_dir or (sys.home .. "/.claude")
	local no_git = a.no_git ~= nil and a.no_git ~= false and a.no_git ~= "0"
	local r = repo.new({ no_git = no_git, map = no_git and repo.load_map(claude_dir .. "/repo-map.json") or nil })
	local idx = index.new({ claude_dir = claude_dir })
	local _, scanned = idx:scan_blocking()
	if not scanned then
		io.stderr:write("warning: could not list " .. claude_dir .. "/projects\n")
	end
	local sessions = idx:export()
	local key = r:key(target)
	local t = tree.build(sessions, function(cwd)
		return r:key(cwd)
	end, key)
	if a.json and a.json ~= "0" and a.json ~= 0 then
		return json.encode(tree.to_data(t))
	end
	local now = a.now and iso_to_epoch(a.now) or nil
	local lines = { repo.label(key) .. " (" .. t.count .. ")" }
	local function flag(v)
		return v ~= nil and v ~= false and v ~= "0" and v ~= 0
	end
	local rows = render.rows(t, {
		now = now,
		expand = flag(a.expand),
		filter = type(a.filter) == "string" and a.filter or nil,
		snippets = flag(a.snippets),
	})
	for _, l in ipairs(render.lines(rows, { width = tonumber(a.width) or 60, ids = a.ids and a.ids ~= "0" })) do
		lines[#lines + 1] = (l:gsub("%s+$", ""))
	end
	return table.concat(lines, "\n")
end

local ok, out = pcall(main)
if not ok then
	io.stderr:write("error: " .. tostring(out) .. "\n")
	os.exit(1)
end
print(out)
