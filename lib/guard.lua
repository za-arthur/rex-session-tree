-- Is a Claude pane at a plain input prompt, so that typing "/resume <id>\r" into
-- it cannot answer a dialog? Pure: everything is passed in.
--
-- Signals (all must agree; anything unknown means "not safe"):
--  1. sessions/<pid>.json: status == "idle" and no waitingFor. (Claude sets
--     status "waiting" + waitingFor "permission prompt" at a permission dialog.)
--  2. Rex program_status records (OSC 7501 that Claude Code sends itself): the
--     record owned by the Claude pid says state "idle" (it says "blocked" with
--     kind "permission"/... at a dialog, also at the trust dialog), and no
--     other claude-code record is not idle.
--  3. The bottom of the screen looks like Claude's input box: a rule line, the
--     "❯" input line(s), a rule line, then a short footer - and nothing that
--     looks like a selection / confirmation UI.
local M = {}

local RULE = string.rep("\226\148\128", 10) -- ten box-drawing "─"
local PROMPT = "\226\157\175" -- "❯"

local function is_rule(l)
	return l:sub(1, #RULE) == RULE
end

-- Lowercased substrings that only appear in dialogs and pickers.
local FORBIDDEN = {
	"do you want to",
	"esc to cancel",
	"esc to exit",
	"enter to confirm",
	"enter to select",
	"to navigate",
	"tab to amend",
	"yes, and",
	"yes, allow",
	"yes, proceed",
	"(y/n)",
	"[y/n]",
	"trust this folder",
	"waiting for permission",
	"allow once",
	"always allow",
	"esc to interrupt",
	"enter to continue",
	"restore code",
	"would you like to proceed",
	"ready to code",
}

local function split_lines(text)
	local lines = {}
	for l in (text .. "\n"):gmatch("(.-)\r?\n") do
		-- Claude prints a no-break space after the prompt character.
		lines[#lines + 1] = (l:gsub("\194\160", " "):gsub("%s+$", ""))
	end
	while #lines > 0 and lines[#lines] == "" do
		lines[#lines] = nil
	end
	return lines
end

local function looks_like_option(l)
	-- "❯ 1. Yes", "  2. No", "❯ 1) Foo"
	local rest = l:match("^%s*" .. PROMPT .. "%s*(.*)$") or l
	return rest:match("^%d+[%.%)]%s") ~= nil
end

--- screen: plain text of the terminal (bottom of it is what counts).
--- Returns true, or false and a reason.
function M.screen_ok(screen)
	if type(screen) ~= "string" or screen == "" then
		return false, "no screen"
	end
	local lines = split_lines(screen)
	local n = #lines
	if n < 3 then
		return false, "screen too short"
	end
	-- Footer: at most 6 lines after the last rule.
	local r2
	for i = n, math.max(1, n - 7), -1 do
		if is_rule(lines[i]) then
			r2 = i
			break
		end
	end
	if not r2 then
		return false, "no input box at the bottom"
	end
	local r1
	for i = r2 - 1, math.max(1, r2 - 12), -1 do
		if is_rule(lines[i]) then
			r1 = i
			break
		end
	end
	if not r1 or r2 - r1 < 2 then
		return false, "no input box"
	end
	local first = lines[r1 + 1]
	if first:sub(1, #PROMPT) ~= PROMPT or not (first:sub(#PROMPT + 1, #PROMPT + 1):match("^[ ]?$")) then
		return false, "input line is not a plain prompt"
	end
	if looks_like_option(first) then
		return false, "option list"
	end
	for i = r1 + 2, r2 - 1 do
		-- continuation lines of a multi-line draft are indented
		if lines[i]:sub(1, 2) ~= "  " or looks_like_option(lines[i]) then
			return false, "unexpected line in input box"
		end
	end
	-- Dialog / picker wording: the footer, and the few lines above the box.
	for i = math.max(1, r1 - 12), n do
		local l = lines[i]
		if i < r1 + 1 or i > r2 - 1 then
			local low = l:lower()
			if looks_like_option(l) then
				return false, "option list"
			end
			for _, f in ipairs(FORBIDDEN) do
				if low:find(f, 1, true) then
					return false, "dialog text: " .. f
				end
			end
		end
	end
	return true
end

--- Decides from the pieces. t = {
---   pid, status, waiting_for  -- sessions/<pid>.json (fresh read)
---   records                   -- program_status records (array) or nil
---   screen                    -- plain text of the pane or nil
--- } Returns true, or false and a reason.
function M.at_prompt(t)
	if t.status ~= "idle" then
		return false, "status " .. tostring(t.status)
	elseif t.waiting_for ~= nil and t.waiting_for ~= "" then
		return false, "waiting for " .. tostring(t.waiting_for)
	end
	local mine = false
	for _, r in ipairs(t.records or {}) do
		local app = r.effective_app or r.app
		if app == "claude-code" then
			if r.state ~= "idle" then
				return false, "rex status " .. tostring(r.state) .. (r.kind and (" (" .. r.kind .. ")") or "")
			end
			if r.owner and tonumber(r.owner.pid) == tonumber(t.pid) then
				mine = true
			end
		end
	end
	if not mine then
		return false, "no idle rex status from claude"
	end
	local ok, why = M.screen_ok(t.screen)
	if not ok then
		return false, "screen: " .. why
	end
	return true
end

return M
