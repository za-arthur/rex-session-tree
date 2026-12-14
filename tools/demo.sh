#!/bin/bash
# Screenshot demo for the README: a fake repo, a fake Claude data dir and a Rex
# window with the dashboard open on them. Never touches ~/.claude, the real
# state dir or ~/.config/rex.
#   tools/demo.sh          (re)create everything under $RST_DEMO_DIR (/tmp/rst-demo)
#   tools/demo.sh clean    close the demo window, kill its processes, delete the dir
# Needs rex, jq, git, luajit. Opens the window in the Rex session of $REX_BLOCK.
set -eu

HERE=$(cd "$(dirname "$0")/.." && pwd)
DEMO=${RST_DEMO_DIR:-/tmp/rst-demo}
case "$DEMO" in /tmp/rst-demo*) ;; *) echo "RST_DEMO_DIR must be /tmp/rst-demo*" >&2; exit 2 ;; esac
LABEL="rex-session-tree demo"
IDS="$DEMO/ids.json"
REX=${REX_BIN:-"$HOME/Library/Application Support/com.superlogical.rex/RexServer/Versions/Current/Rex Server.app/Contents/MacOS/rex"}
[ -x "$REX" ] || REX=$(command -v rex)

# ps start time of a pid, as the pid guard compares it (UTC, spaces collapsed)
procstart() { env TZ=UTC ps -o lstart= -p "$1" 2>/dev/null | tr -s ' ' | sed 's/^ //; s/ $//'; }

clean() {
	if [ -f "$IDS" ]; then
		local session window
		session=$(jq -r '.session' "$IDS")
		window=$(jq -r '.window' "$IDS")
		# the window holds the work pane, the two live panes and the dashboard
		"$REX" window close -s "$session" "$window" >/dev/null 2>&1 || true
		# a process is killed only when its pid still has the recorded start time
		jq -r '.pids[] | "\(.pid)|\(.start)"' "$IDS" | while IFS='|' read -r pid start; do
			if [ -n "$pid" ] && [ "$(procstart "$pid")" = "$start" ]; then
				kill "$pid" 2>/dev/null || true
			fi
		done
	fi
	rm -rf "$DEMO"
}

if [ "${1:-}" = "clean" ]; then
	clean
	echo "demo cleaned"
	exit 0
fi

clean
mkdir -p "$DEMO"
REPO_LINK="$DEMO/acme-api"
mkdir -p "$REPO_LINK"
REPO=$(cd "$REPO_LINK" && pwd -P) # transcripts use the physical path (/private/tmp on macOS)
CLAUDE="$DEMO/claude"
STATE="$DEMO/state"
mkdir -p "$CLAUDE/sessions" "$STATE"

# --- fake git repo -------------------------------------------------------------------
g() { git -C "$REPO" -c user.name="Demo Dev" -c user.email="dev@example.com" "$@"; }
commit() { # message, days ago
	local d
	d=$(date -u -v-"$2"d +%Y-%m-%dT%H:%M:%SZ)
	GIT_AUTHOR_DATE=$d GIT_COMMITTER_DATE=$d g commit -q -m "$1"
}
git init -q -b main "$REPO"
mkdir -p "$REPO/app"
printf '# acme-api\n\nA small demo API.\n' >"$REPO/README.md"
printf 'def create_app():\n    return {}\n' >"$REPO/app/main.py"
g add -A && commit "Initial commit" 14
printf 'def health():\n    return "ok"\n' >"$REPO/app/health.py"
g add -A && commit "Add health check endpoint" 9
g checkout -q -b fix/login-redirect
printf 'def safe_next(url):\n    return url.startswith("/")\n' >"$REPO/app/redirect.py"
g add -A && commit "Validate the next= redirect target" 1
g checkout -q main
g checkout -q -b feat/rate-limiting
printf 'class TokenBucket:\n    pass\n' >"$REPO/app/limiter.py"
g add -A && commit "Add token bucket limiter skeleton" 2

# --- fake Claude data dir ------------------------------------------------------------
IDS_OUT=$(luajit "$HERE/tools/demo_gen.lua" "$CLAUDE" "$REPO")
BUSY=${IDS_OUT#busy=}; BUSY=${BUSY%% *}
IDLE=${IDS_OUT##*idle=}

# folds: the subagent group of the busy session is open (default is folded)
KEY=$(cd "$REPO/.git" && pwd -P)
jq -n --arg k "$KEY" --arg a "a:$BUSY" '{($k): {($a): false}}' >"$STATE/folds.json"

# --- Rex window: work pane (origin) left, two fake live Claude panes right ------------
win=$("$REX" window new "$LABEL" -c "$REPO" --json)
SESSION=$(echo "$win" | jq -r '.session_id // empty')
[ -n "$SESSION" ] || SESSION=$("$REX" whoami --json | jq -r '.session_id')
WINDOW=$(echo "$win" | jq -r '.window_id')
WORK=$(echo "$win" | jq -r '.block_ids[0]')
live_pane() { # anchor, direction, ratio, label -> block id
	"$REX" split -s "$SESSION" -b "$1" --split="$2" --ratio "$3" --focus=false -c "$REPO" --label "$4" --shell=none --json \
		-- /bin/sh -c 'exec -a claude sleep 86400' | jq -r '.block_ids[0]'
}
P1=$(live_pane "$WORK" right 40 "claude (busy)")
P2=$(live_pane "$P1" below 50 "claude (idle)")

pid_of() { # block -> pid of its foreground process (the sleep)
	local i p
	for i in 1 2 3 4 5 6 7 8 9 10; do
		p=$("$REX" block call -s "$SESSION" -b "$1" process | jq -r '.foreground.pid // empty')
		if [ -n "$p" ] && ps -o command= -p "$p" 2>/dev/null | grep -q 'sleep\|claude'; then
			echo "$p"; return
		fi
		sleep 0.3
	done
	echo "no pid for $1" >&2; return 1
}
PID1=$(pid_of "$P1")
PID2=$(pid_of "$P2")
START1=$(procstart "$PID1")
START2=$(procstart "$PID2")
session_file() { # pid sid status start cwd
	jq -n --argjson pid "$1" --arg sid "$2" --arg status "$3" --arg start "$4" --arg cwd "$5" \
		'{pid: $pid, sessionId: $sid, status: $status, kind: "interactive", cwd: $cwd, procStart: $start}' >"$CLAUDE/sessions/$1.json"
}
session_file "$PID1" "$BUSY" busy "$START1" "$REPO"
session_file "$PID2" "$IDLE" idle "$START2" "$REPO"
jq -n --arg s "$SESSION" --arg w "$WINDOW" --arg b "$WORK" \
	--argjson p1 "$PID1" --arg s1 "$START1" --argjson p2 "$PID2" --arg s2 "$START2" \
	'{session: $s, window: $w, work: $b, pids: [{pid: $p1, start: $s1}, {pid: $p2, start: $s2}]}' >"$IDS"

# --- show the new tab so the app sizes its panes (the float is sized from them) --------
# The app only sizes the panes of the tab it shows, so a float opened in a tab that
# was never shown would be sized for a default 80x24 window. The tab is shown for a
# moment and the app goes back to the previous one afterwards (RST_DEMO_STAY=1 stays).
tab_index() { # window id -> 1-based position in the session
	"$REX" session inspect "$SESSION" --json | jq -r --arg w "$1" '[.windows[].window_id] | index($w) + 1'
}
APP=$("$REX" client ls --json | jq -r '[.clients[] | select(.info.kind == "app")][0].client_id // empty')
BACK=""
if [ -n "$APP" ]; then
	HOME_WIN=$("$REX" whoami --json | jq -r '.window_id // empty')
	[ -n "$HOME_WIN" ] && BACK=$(tab_index "$HOME_WIN")
	"$REX" -C "$APP" do client.tab.goto index="$(tab_index "$WINDOW")" >/dev/null 2>&1 || true
	for i in $(seq 1 20); do
		owner=$("$REX" block call -s "$SESSION" -b "$WORK" size | jq -r '.owner // empty')
		[ -n "$owner" ] && break
		sleep 0.25
	done
fi

# --- the dashboard float ---------------------------------------------------------------
"$REX" focus -s "$SESSION" "$WINDOW" >/dev/null
"$REX" focus -s "$SESSION" "$WORK" >/dev/null
"$REX" -s "$SESSION" do "$HERE/tools/demo_open.lua" session="$SESSION" block="$WORK" rex="$REX" \
	claude_dir="$CLAUDE" state="$STATE" ${RST_DEMO_DEBUG:+debug=1} >/dev/null

DASH=""
for i in $(seq 1 40); do
	DASH=$("$REX" block ls -s "$SESSION" --json | jq -r '[.. | objects | select(.label? == "Session Tree Dashboard") | .block_id][0] // empty')
	[ -n "$DASH" ] && "$REX" capture -s "$SESSION" -b "$DASH" --trim 2>/dev/null | grep -q '[0-9] session' && break
	sleep 0.5
done
[ -n "$DASH" ] || { echo "dashboard did not open" >&2; exit 1; }
jq --arg d "$DASH" '.dash = $d' "$IDS" >"$IDS.tmp" && mv "$IDS.tmp" "$IDS"

# select the busy session's row so the info column has details
for i in 1 2 3 4 5 6 7 8 9 10 11 12; do
	"$REX" capture -s "$SESSION" -b "$DASH" --trim | grep -q 'Token bucket limiter' && break
	sleep 0.3
done
"$REX" send-key -s "$SESSION" -b "$DASH" g >/dev/null
"$REX" send-key -s "$SESSION" -b "$DASH" j >/dev/null
sleep 0.5
"$REX" capture -s "$SESSION" -b "$DASH" --trim
if [ -n "$APP" ] && [ -n "$BACK" ] && [ -z "${RST_DEMO_STAY:-}" ]; then
	"$REX" -C "$APP" do client.tab.goto index="$BACK" >/dev/null 2>&1 || true
fi
echo
echo "demo window: \"$LABEL\" ($WINDOW); close with: tools/demo.sh clean"
