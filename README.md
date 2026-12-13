# rex-session-tree

A [Rex](https://www.superlogical.com/rex) extension that shows Claude Code
conversations as a tree, scoped to the repo of a pane, and switches between
them. Two modes share the same tree, keys and switching logic:

- **Sidebar**: a docked panel per tab, fed by a background watcher.
- **Dashboard**: a centred floating layer over the current tab that does
  everything itself. **It needs no watcher.**

Tree: repo, then the git branch of each session's latest message, then
sessions by last activity, with forks nested under the session they forked
from. Sessions are read from `~/.claude/projects/*/*.jsonl` (read-only).

## Install

Needs `jq` and `claude` on PATH (macOS).

```sh
git clone git@github.com:za-arthur/rex-session-tree.git ~/.config/rex/extensions/rex-session-tree
```

Add to `~/.config/rex/init.lua`:

```lua
dofile(os.getenv("HOME") .. "/.config/rex/extensions/rex-session-tree/init.lua")
```

Then `rex config reload`. This registers:

| Action | Key | Mode |
| --- | --- | --- |
| `rex_session_tree_toggle` ("Toggle Session Tree Sidebar") | `cmd+shift+e` | sidebar; starts the watcher, one per server |
| `rex_session_tree_dashboard` ("Session Tree Dashboard (float)") | `cmd+shift+j` | floating dashboard |

Set the globals `REX_SESSION_TREE_KEY` / `REX_SESSION_TREE_DASHBOARD_KEY` before
the `dofile` to use other keys. Set `REX_SESSION_TREE_WATCHER = false` to skip
the watcher and the sidebar (dashboard only).

## Dashboard (float, no watcher)

The action opens a floating layer of about 100x30 cells (clamped to the
window), centred over the tab, for the repo of the pane that was focused (if
that is the sidebar or a dashboard, the tab's first work pane). Run again in
the same tab it closes the float. Selecting a session acts and closes the
float; a refusal or error keeps it open and shows the message.

How it works without a watcher: `dashboard.lua` (started by `rex do` in the
float) resolves the origin pane's folder to its repo, scans the transcripts
itself and shows the tree at once with a "scanning..." note. The repo's project
folders are read first (the folder name is a lossy slug of the path, so cached
folders of sessions with a cwd in the repo count too), then everything else, so
fork parents in other repos resolve. The cache (`index-cache.json`,
`repos.json`) is shared with the watcher in the state dir and written
atomically (temp file and rename; a concurrent writer is fine, the last one
wins, both are regenerable). A warm cache gives the full tree in well under a
second. Nothing runs after the float closes (the commands it started are
killed on close, and Rex stops them if the float is closed from outside).

Responsiveness: the dashboard never waits for an external command. Rex only
delivers `rex.exec.start` output, timers and events while the script is not
inside `rex.sleep`/`rex.wait`/`rex.exec` (verified), so it is driven by one
`rex.every(0.02)` timer instead of a sleep loop. Each turn reads the keys and
draws, then spends about 6 ms on background work. jq (transcript scan), git
(repo of a cwd, branch), `find`/`stat` (listing) and `ps` (pid guard) run
through `lib/jobs.lua` (`rex.exec.start`, at most 2 jq/git and 1 of each other
kind at a time, output split into lines by `lib/linebuf.lua` and folded a few
lines per turn). A file's new lines are folded into a private copy of its
summary and swapped in when jq finished OK, so the cache offsets stay exact.
Every 2 s: one `find`+`stat` of the transcripts (only grown files are read), one
of `~/.claude/sessions` (only changed files are read) plus one `ps`, and the
branch. The live map of panes is event driven (`lib/livemap.lua`):
all panes are read once at start (`session.attach`, `session.view`, `process`),
then `terminal.process_changed`, `block_closed`, `session_created` and
`session_view_changed` update it; a 10 s check attaches to sessions it missed.
The tree is rebuilt only when the index or the repo answers changed
(generation counters, `lib/sched.lua`), the rows only when the tree, the live
map, a fold, the filter or the clock changed (not for j/k), and the cache is
saved every 30 s (not while keys arrive) and at close.

Debugging: start it with `debug=1` (and `state=<dir>` for a private state dir
to measure a cold cache) to get `<state dir>/dashboard-debug.log`: per phase
timings, `K` key-to-paint, `G` gaps between turns (what a key waits for). No
transcript contents are logged.

Enter uses the same switch logic and guards as the sidebar (focus the live
pane, resume in place in an idle Claude pane, refuse a session live outside
Rex, else a split), with the origin pane as the "last work block". After
success the float closes and focus is put on the target pane.

Layout at 70 columns or more: the tree on the left (about 60%), an info column
for the selected row on the right (`p` hides it), a header with repo, branch
and session count, a footer with key hints. Narrower floats use one column
(`p` shows the info box below the tree).

Keys are those of the sidebar, except: `Enter`, `o` and `f` close the float
after they succeed, `q` always closes it, `Esc` clears an active filter and
otherwise closes, `p` toggles the info column, and `r` rescans in-process.

## Keys (sidebar; the dashboard is the same, see above)

| Key | Action |
| --- | --- |
| `j` / `k`, arrows | move |
| `g` / `G` | jump to the top / bottom |
| `Enter` | switch to the session; resume it in place when safe (folds a group) |
| `o` | open the session in a new split (always) |
| `f` | fork: a split running `claude --resume <id> --fork-session` in the session's latest cwd (also for a live session) |
| `h` / `←` | fold; on a leaf or a folded row, jump to the parent |
| `l` / `→` | unfold |
| `Space` | toggle fold |
| `p` | toggle an info box at the bottom (id, title, cwd, branch, first/last time, messages, live status, first/last prompt) |
| `/` | incremental filter on title, prompt snippets and branch (case-insensitive); matches show with their ancestors. `Enter` confirms, `Esc` clears |
| `?` | key help |
| `r` | rescan everything |
| `q` | hide the sidebar |

The footer shows a compact hint (`↵ open  f fork  / find  ? help` at 32
columns); the filter text is also shown in the header.

Rows under a session (folds live in memory only):

- `↪ (n)` a continued-in chain A, B, C collapsed into one row headed by the
  newest session. The older ones are under `↪ earlier (n-1)` (folded by
  default). Enter targets the head. A chain whose newer file is missing ends at
  the last existing session and is marked `↪ (1?)`.
- `↺ edit 14:02 "snippet"` an abandoned rewind/edit branch: a prompt that is
  not on the path to the active leaf, where its parent had two or more real
  user prompts (parallel tool results are not branches). Open by default. Enter
  resumes or focuses the owning session and says "use /rewind (Esc Esc) to pick
  this branch".
- `» N subagents` (folded by default): one row `» <agentType>: <description>`
  per `agent-<id>.meta.json`; `◦` marks one that has not finished. Only the
  meta files are read, and only when they change. Enter acts on the owning
  session.

Glyphs: `●` busy, `○` idle, `◌ RO` live outside Rex (read-only, cannot be
switched to). Enter on a live session focuses its pane (a session live outside
Rex is refused).

Enter on a dead session resumes it in place: it types `/resume <id>` into an
existing Claude pane (the tab's last focused pane if Claude runs there, else
the only Claude pane of the tab) and focuses that pane. It clears a draft in
the input box first (Ctrl-E, Ctrl-K, Ctrl-U; never Esc). It only does so when
the pane's Claude is verifiably at a plain input prompt, checked right before
typing (and again before the Enter): `status` idle with no `waitingFor` in
`~/.claude/sessions/<pid>.json`, Rex's `program_status` for the Claude pid
idle (not blocked/working), and the bottom of the screen looks like Claude's
input box with no dialog or option list (`lib/guard.lua`); and it runs in the same project directory (after
realpath) as the session's latest cwd. Otherwise, or with `o`, it runs
`claude --resume <id>` in a split next to the last focused pane, in the
session's latest cwd. The footer says which happened, for example
"resumed in pane" or "busy -> opened split".

## Headless

```sh
luajit cli.lua repo=/path/to/repo            # text tree
luajit cli.lua repo=/path/to/repo json=1
luajit cli.lua repo=/path/to/repo expand=1 width=32 filter=text snippets=1
rex do cli.lua repo=/path/to/repo
luajit tests/run.lua                         # tests (golden files in tests/golden)
```

State files live in `~/.config/rex/state/rex-session-tree/`.
The CLI hides prompt snippets of `↺` rows unless `snippets=1`, and shows times
in UTC (the sidebar uses the local zone).

Not in this version: mouse, auto-show, persisted folds. Layout decisions
and the dashboard frame are pure (`lib/dash.lua`) and covered by `tests/run.lua`;
the terminal plumbing shared by both UIs is `lib/tui.lua`.
