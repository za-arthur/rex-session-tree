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
a tiled pane, a sidebar).

**Toggle** (`cmd+shift+j` again): a floating dashboard in the window is closed.
A docked one is focused when it is not focused, and closed when it already is.
Close it any time with `q` or ``Esc`.

**Keys** are in the table below.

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


## Development

Internals, debugging, the CLI and tests: [doc/DEVELOPMENT.md](doc/DEVELOPMENT.md).

Planned improvements: [doc/TODO.md](doc/TODO.md).
