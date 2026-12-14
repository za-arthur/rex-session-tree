-- Generates the fake Claude data dir of the screenshot demo (tools/demo.sh).
--   luajit tools/demo_gen.lua <claude_dir> <repo_path>
-- Writes <claude_dir>/projects/<slug>/*.jsonl (+ subagent metas) for a made-up
-- repo; everything is generic. Prints "busy=<id> idle=<id>": the sessions that
-- demo.sh marks live. Nothing outside <claude_dir> is touched.
local root = debug.getinfo(1, "S").source:match("^@?(.*)/tools/demo_gen%.lua$") or "."
local json = dofile(root .. "/lib/json.lua")

local claude_dir, repo = arg[1], arg[2]
if not claude_dir or claude_dir == "" or not repo or repo == "" then
	io.stderr:write("usage: demo_gen.lua <claude_dir> <repo_path>\n")
	os.exit(2)
end
local slug = repo:gsub("[/%.]", "-")
local pdir = claude_dir .. "/projects/" .. slug
os.execute("mkdir -p '" .. pdir .. "'")

local now = os.time()
local function iso(min_ago)
	return os.date("!%Y-%m-%dT%H:%M:%S", now - math.floor(min_ago * 60)) .. ".000Z"
end
local MIN, HOUR, DAY = 1, 60, 1440

local function sid(n)
	return string.format("%08x-d3d0-4a1b-8c2d-%012x", 0xd3a00000 + n, 0xacde00000000 + n)
end
local ids = { R1 = 1, R2 = 2, R3 = 3, R4 = 4, F1 = 5, F2 = 6, F3 = 7, P1 = 8, P2 = 9, P3 = 10, E = 11, D = 12 }
for k, n in pairs(ids) do
	ids[k] = sid(n)
end

local uuid_n = 0
local function uuid()
	uuid_n = uuid_n + 1
	return string.format("%08x-0000-4000-8000-%012x", 0xabcd0000 + uuid_n, uuid_n)
end

local function write_lines(path, recs)
	local f = assert(io.open(path, "w"))
	for _, r in ipairs(recs) do
		f:write(json.encode(r), "\n")
	end
	f:close()
end

--- Appends one prompt/reply pair. Returns the prompt uuid and the reply uuid.
local function turn(recs, S, parent, min_ago, prompt, reply, branch)
	local u, a = uuid(), uuid()
	local common = { isSidechain = false, cwd = repo, gitBranch = branch or S.branch, sessionId = S.id }
	local function rec(t, id, par, ts, msg)
		local r = { type = t, uuid = id, parentUuid = par, timestamp = ts, message = msg }
		for k, v in pairs(common) do
			r[k] = v
		end
		recs[#recs + 1] = r
	end
	rec("user", u, parent, iso(min_ago), { role = "user", content = prompt })
	rec("assistant", a, u, iso(min_ago - 0.7), { role = "assistant", content = { { type = "text", text = reply } } })
	return u, a
end

local function finish(S, recs, last_user, last_prompt)
	recs[#recs + 1] = { type = "last-prompt", lastPrompt = last_prompt, leafUuid = last_user, sessionId = S.id }
	if S.custom then
		recs[#recs + 1] = { type = "custom-title", customTitle = S.custom, sessionId = S.id }
	end
	if S.ai then
		recs[#recs + 1] = { type = "ai-title", aiTitle = S.ai, sessionId = S.id }
	end
end

--- Plain session: turns = { {min_ago, prompt, reply}, ... } in order.
local function plain(S, turns)
	local recs, parent, lu, lp = {}, nil, nil, nil
	for _, t in ipairs(turns) do
		local u, a = turn(recs, S, parent, t[1], t[2], t[3])
		parent, lu, lp = a, u, t[2]
	end
	finish(S, recs, lu, lp)
	S.recs, S.tip, S.last_user = recs, parent, lu
	return S
end

--- Fork: replays every message of `from` (with forkedFrom pointing at it), then
--- adds own turns.
local function fork(S, from, turns)
	local recs = {}
	for _, r in ipairs(from.recs) do
		if r.type == "user" or r.type == "assistant" then
			local c = {}
			for k, v in pairs(r) do
				c[k] = v
			end
			c.sessionId = S.id
			c.forkedFrom = { sessionId = from.id, messageUuid = r.uuid }
			recs[#recs + 1] = c
		end
	end
	local parent, lu, lp = from.tip, nil, nil
	for _, t in ipairs(turns) do
		local u, a = turn(recs, S, parent, t[1], t[2], t[3])
		parent, lu, lp = a, u, t[2]
	end
	finish(S, recs, lu, lp)
	S.recs, S.tip = recs, parent
	return S
end

local all = {}
local function add(S)
	all[#all + 1] = S
	write_lines(pdir .. "/" .. S.id .. ".jsonl", S.recs)
	return S
end

local RL, FX, MN = "feat/rate-limiting", "fix/login-redirect", "main"

-- feat/rate-limiting: busy live session with subagents, a fork, a fork of a fork
local R1 = add(plain({ id = ids.R1, branch = RL, custom = "Token bucket limiter" }, {
	{ 26 * HOUR, "Add token bucket rate limiter to /api/v1", "I'll start by looking at how requests flow through the middleware stack." },
	{ 25 * HOUR, "Keep the limits configurable per API key", "Added a LimitConfig with per-key overrides and a default tier." },
	{ 3 * HOUR, "Return 429 with a Retry-After header when the bucket is empty", "Done. The middleware now answers 429 and sets Retry-After in seconds." },
	{ 6, "Run the new limiter against the load test script and summarize", "Running the load test now with 200 concurrent clients." },
}))
local R2 = add(fork({ id = ids.R2, branch = RL, ai = "Sliding window variant" }, R1, {
	{ 5 * HOUR, "What if we used a sliding window instead of a token bucket?", "A sliding window log is simpler to reason about but uses more memory per key." },
	{ 4.5 * HOUR, "Prototype it behind a feature flag", "Prototype added as SlidingWindowLimiter, enabled with RATE_LIMIT_MODE=window." },
}))
add(fork({ id = ids.R3, branch = RL, custom = "Sliding window on Redis" }, R2, {
	{ 70, "Store the window counters in Redis so limits hold across instances", "Switched the counters to Redis sorted sets with a Lua script for atomic updates." },
	{ 50, "Add a fallback to in-memory counting when Redis is unavailable", "Added a circuit breaker that falls back to local counters and logs a warning." },
}))
add(plain({ id = ids.R4, branch = RL, ai = "Rate limit response headers" }, {
	{ 3 * DAY, "Add X-RateLimit-Limit and X-RateLimit-Remaining headers to responses", "Headers are now set by the limiter middleware on every response." },
	{ 3 * DAY - 40, "Document them in the OpenAPI spec", "Added the three headers to the shared response components." },
}))

-- fix/login-redirect: idle live session, two more
add(plain({ id = ids.F1, branch = FX, custom = "Fix login redirect" }, {
	{ 95, "Users are redirected to an external URL after login when next= is set. Fix it.", "The redirect target is used unvalidated. I'll restrict it to relative paths and an allowlist." },
	{ 40, "Reject protocol-relative URLs like //example.org too", "Good catch. The check now also rejects URLs starting with // and backslash variants." },
	{ 12, "Show a flash message when the redirect target is rejected", "Added a flash message and fall back to the dashboard route." },
}))
add(plain({ id = ids.F2, branch = FX, ai = "SameSite cookie on callback" }, {
	{ 4 * HOUR, "The session cookie is missing after the OAuth callback in Safari. Investigate.", "Likely SameSite=Strict dropping the cookie on the cross-site redirect. Checking the cookie settings." },
	{ 3.8 * HOUR, "Switch the session cookie to SameSite=Lax and add a test", "Changed to Lax for the session cookie and added a callback test." },
}))
add(plain({ id = ids.F3, branch = FX, ai = "Redirect allowlist tests" }, {
	{ 6 * DAY, "Add regression tests for the redirect allowlist", "Added table-driven tests for relative, absolute and malformed targets." },
}))

-- main: continued-in chain of three
local P1 = plain({ id = ids.P1, branch = MN, ai = "Plan Postgres 16 upgrade" }, {
	{ 6 * DAY, "Plan the upgrade from Postgres 14 to 16 for the API database", "Here is a plan: audit extensions, test with pg_upgrade, then cut over in a window." },
})
P1.recs[#P1.recs + 1] = { type = "continued-in", continuedInSessionId = ids.P2, timestamp = iso(6 * DAY - 30) }
add(P1)
local P2 = plain({ id = ids.P2, branch = MN, ai = "Postgres 16 schema scripts" }, {
	{ 5 * DAY, "Continue the Postgres upgrade: update the schema migration scripts", "Updated the scripts to drop removed syntax and pin the extension versions." },
})
P2.recs[#P2.recs + 1] = { type = "continued-in", continuedInSessionId = ids.P3, timestamp = iso(5 * DAY - 30) }
add(P2)
add(plain({ id = ids.P3, branch = MN, custom = "Postgres 16 upgrade" }, {
	{ 2 * DAY, "Finish the Postgres upgrade: write the verification and rollback steps", "Added a verification checklist and a rollback script to the runbook." },
}))

-- main: a rewind/edit branch (two real prompts under one reply, leaf on the second)
do
	local S = { id = ids.E, branch = MN, ai = "Webhook retry backoff" }
	local recs = {}
	local u1, a1 = turn(recs, S, nil, 30 * HOUR, "Add a retry loop to the webhook sender", "I'll wrap the delivery call in a loop with a maximum of five attempts.")
	turn(recs, S, a1, 29 * HOUR, "Use exponential backoff with jitter for the retry loop", "Implemented backoff with full jitter, capped at 30 seconds.")
	local u3, a3 = turn(recs, S, a1, 28 * HOUR, "Use a fixed delay instead, it is easier to debug", "Switched to a fixed two second delay between attempts.")
	local u4 = turn(recs, S, a3, 24 * HOUR, "Now add tests for the retry behaviour", "Added tests that count attempts using a fake transport.")
	finish(S, recs, u4, "Now add tests for the retry behaviour")
	S.recs = recs
	add(S)
end

add(plain({ id = ids.D, branch = MN, ai = "API error code docs" }, {
	{ 9 * DAY, "Document the error codes returned by /api/v1 in the reference", "Collected the codes from the handlers and added an Errors page." },
	{ 9 * DAY - 25, "Add a table of the HTTP status for each code", "Added the table with status, code and a short description." },
}))

-- subagents of the busy session (metas only; one unfinished)
local adir = pdir .. "/" .. ids.R1 .. "/subagents"
os.execute("mkdir -p '" .. adir .. "'")
local metas = {
	{ "aa1", "Explore", "Find existing middleware hooks in the API layer", "haiku", true },
	{ "bb2", "Plan", "Design per-key limit storage and eviction", "opus", true },
	{ "cc3", "Explore", "Survey Redis client usage across services", "haiku", false },
}
for i, m in ipairs(metas) do
	local f = assert(io.open(adir .. "/agent-" .. m[1] .. ".meta.json", "w"))
	f:write(json.encode({ agentType = m[2], description = m[3], model = m[4], toolUseId = "toolu_demo" .. i, finished = m[5], spawnDepth = 1 }))
	f:close()
end

print("busy=" .. ids.R1 .. " idle=" .. ids.F1)
