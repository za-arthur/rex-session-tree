# rex-session-tree

A [Rex](https://www.superlogical.com/rex) extension: a dashboard that shows
Claude Code conversations as a tree, scoped to the repo of a pane, and switches
between them. It opens as a floating layer and can be docked into the tiled
layout, where it follows the focused pane.

![The dashboard over a Rex window, with demo data](doc/dashboard.png)

Tree: repo, then the git branch of each session's latest message, then
sessions by last activity, with forks nested under the session they forked
from. Sessions are read from `~/.claude/projects/*/*.jsonl` (read-only).

## Install

Needs `jq` and `claude` on PATH (macOS). Clone or symlink the repo to
`~/.config/rex/extensions/rex-session-tree` (any location works; `init.lua`
finds its own folder from the path it is loaded with):

```sh
git clone git@github.com:za-arthur/rex-session-tree.git ~/.config/rex/extensions/rex-session-tree
# or: ln -s ~/sources/rex-session-tree ~/.config/rex/extensions/rex-session-tree
```

Add to `~/.config/rex/init.lua`:

```lua
dofile(os.getenv("HOME") .. "/.config/rex/extensions/rex-session-tree/init.lua")
```

Then `rex config reload`. This registers the action `rex_session_tree_dashboard`
("Session Tree Dashboard") on `cmd+shift+j`. Set the global
`REX_SESSION_TREE_DASHBOARD_KEY` before the `dofile` to use another key.

## Using it

**Floating.** The scope is fixed to the pane it was opened from. Enter, `o` and
`f` act and then close the float, with focus on the target pane; a refusal or
error keeps it open and shows the message.

**Docked.** Dock the float into the layout with Rex's move shortcuts (it becomes
a tiled pane, a sidebar). The dashboard notices (it reads `session.view` on
`session_view_changed`, so it also notices a change of window or session):

- Enter, `o` and `f` act but the dashboard stays open, focus on the target pane.
- It follows the focused pane of its window: when focus moves to another
  terminal pane, that pane's cwd is resolved to its repo (asynchronously), the
  tree is re-scoped, and the pane becomes the origin, the "last work block" for
  in-place resume. Focus on the dashboard itself, or on a non-terminal pane, is
  ignored.

**Toggle** (`cmd+shift+j` again): a floating dashboard in the window is closed.
A docked one is focused when it is not focused, and closed when it already is
(so the key always brings you to it first). Close it any time with `q` or
`Esc`.

**Keys** are in the table below. `Esc` clears an active filter first and
otherwise closes, in both states; `q` always closes; `p` toggles the info
column; `r` rescans in-process.

## Keys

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
| `q` / `Esc` | close (`Esc` clears an active filter first) |

The footer shows a compact hint (`↵ open  f fork  / find  ? help` at 32
columns); the filter text is also shown in the header.

## Mouse

Mouse reporting is on while the dashboard is open (SGR mode 1000/1006) and
always switched off again on exit.

- Left click on a row selects it. Clicking the row that is already selected,
  or a second click on a row within 400 ms, does what `Enter` does.
- Clicking the fold glyph (`▸`/`▾`, one cell either side) of a foldable row
  toggles the fold (and selects the row).
- The wheel moves the selection by 3 rows, wherever the pointer is.
- Clicks on the header, the footer, the info column, empty space, ghost
  (`⑂`) rows, other buttons and drags do nothing. While the `/` prompt is open
  a click only selects (it never opens). Terminal text selection needs the
  usual modifier (Shift, or Option in some terminals).

## Folds

Folds are remembered per repo across popups (`folds.json` in the state dir):
only rows you changed from the default are stored; entries for sessions that
no longer exist are dropped when saving. They are written with the cache save
(every 30 s while changed) and when the dashboard closes.

Rows under a session (folded or open as you left them; the defaults are below):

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

## Development

Internals, debugging, the CLI and tests: [doc/DEVELOPMENT.md](doc/DEVELOPMENT.md).

Planned improvements: [doc/TODO.md](doc/TODO.md).
