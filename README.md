# rex-session-tree

A [Rex](https://www.superlogical.com/rex) extension that shows Claude Code
conversations as a tree in a docked sidebar, one per tab, scoped to the repo of
the tab's focused pane, and switches between them.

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

Then `rex config reload`. This registers the action `rex_session_tree_toggle`
("Toggle Session Tree Sidebar") bound to `cmd+shift+e` (set the global
`REX_SESSION_TREE_KEY` before the `dofile` to use another key) and starts the
watcher, one per server.

## Keys (in the sidebar)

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

Not in this version: mouse, auto-show, persisted folds.
