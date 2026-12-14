-- Process and file helpers that work both inside Rex (rex.exec) and in plain
-- luajit (io.popen), so the pure parts of the extension can be tested headless.
local M = {}

M.home = os.getenv("HOME") or ""

local function shq(s)
	return "'" .. tostring(s):gsub("'", "'\\''") .. "'"
end
M.shq = shq

local function in_rex()
	return rawget(_G, "rex") ~= nil and rawget(_G, "REX_ST_HEADLESS") == nil
end

--- Runs argv (no shell). Returns { ok, code, stdout } or nil, err.
function M.exec(argv, opts)
	opts = opts or {}
	if in_rex() then
		local r, err = rex.exec(argv, { timeout = opts.timeout or 30, cwd = opts.cwd })
		if r == nil then
			return nil, err
		end
		return { ok = r.ok, code = r.code, stdout = r.stdout or "" }
	end
	local parts = {}
	for i, a in ipairs(argv) do
		parts[i] = shq(a)
	end
	local cmd = table.concat(parts, " ")
	if opts.cwd then
		cmd = "cd " .. shq(opts.cwd) .. " && " .. cmd
	end
	local p = io.popen("( " .. cmd .. " ) 2>/dev/null; echo \"__RC__$?\"", "r")
	if not p then
		return nil, "popen failed"
	end
	local out = p:read("*a")
	p:close()
	local code = tonumber(out:match("__RC__(%d+)%s*$")) or 1
	out = out:gsub("__RC__%d+%s*$", "")
	return { ok = code == 0, code = code, stdout = out }
end

function M.read_file(path)
	local f = io.open(path, "rb")
	if not f then
		return nil
	end
	local s = f:read("*a")
	f:close()
	return s
end

--- Written to a temp file and renamed, so readers never see half a file.
-- The temp name must differ between processes (two dashboards may
-- write the same cache file at the same time): the address of a fresh table
-- varies per process, and a counter per write.
local token = tostring({}):match("0x(%x+)") or tostring(math.random(1, 1e9))
local counter = 0

function M.write_atomic(path, text)
	counter = counter + 1
	local tmp = path .. ".tmp" .. tostring(os.time()) .. "-" .. token .. "-" .. counter
	local f = io.open(tmp, "wb")
	if not f then
		return false
	end
	f:write(text)
	f:close()
	if not os.rename(tmp, path) then
		os.remove(tmp)
		return false
	end
	return true
end

function M.mkdir_p(dir)
	return M.exec({ "mkdir", "-p", dir })
end

function M.is_dir(path)
	local r = M.exec({ "test", "-d", path })
	return r ~= nil and r.ok
end

--- A lib/jobs.lua spawn that runs the command to completion at once: the
--- whole stdout goes to o.on_stdout in one piece and the handle is already
--- finished. For blocking callers (CLI, tests); see Jobs:run_idle.
function M.spawn_sync(argv, o)
	o = o or {}
	local r, err = M.exec(argv, { cwd = o.cwd, timeout = o.timeout })
	if not r then
		return nil, err
	end
	if o.on_stdout and r.stdout ~= "" then
		o.on_stdout(r.stdout)
	end
	return {
		running = function()
			return false
		end,
		result = function()
			return { ok = r.ok, code = r.code }
		end,
		kill = function() end,
	}
end

return M
