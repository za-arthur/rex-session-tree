# Development

Internals of rex-session-tree. For installation and usage see the [README](../README.md).

## How it works

`dashboard.lua` (started by `rex do` inside the layer) resolves the origin
pane's folder to its repo, scans the transcripts itself and shows the tree at
once with a "scanning..." note. The repo's project folders are read first (the
folder name is a lossy slug of the path, so cached folders of sessions with a
cwd in the repo count too), then everything else, so fork parents in other repos
resolve. The cache (`index-cache.json`, `repos.json`) lives in the state dir and
is written atomically (temp file and rename; a concurrent writer is fine, the
last one wins, both are regenerable). A warm cache gives the full tree in well
under a second. Nothing runs after the dashboard closes (the commands it
started are killed on close, and Rex stops them if the pane is closed from
outside).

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
branch. The live map of panes is event driven (`lib/livemap.lua`): all panes are
read once at start (`session.attach`, `session.view`, `process`), then
`terminal.process_changed`, `block_closed`, `session_created` and
`session_view_changed` update it; a 10 s check attaches to sessions it missed
and re-reads the dashboard's own placement. The tree is rebuilt only when the
index or the repo answers changed (generation counters, `lib/sched.lua`), the
rows only when the tree, the live map, a fold, the filter or the clock changed
(not for j/k), and the cache is saved every 30 s (not while keys arrive) and at
close.

Whether the dashboard floats or is docked is decided from its own block in
`session.view` (`dash.placement`: its layer is `tiled` or not), read at action
time and on every view change. The decisions (close after an action, follow the
focus, the toggle) are pure functions in `lib/dash.lua`, covered by
`tests/run.lua`.

Debugging: start it with `debug=1` (and `state=<dir>` for a private state dir
to measure a cold cache) to get `<state dir>/dashboard-debug.log`: per phase
timings, `K` key-to-paint, `G` gaps between turns (what a key waits for). No
transcript contents are logged. The action does not pass these; run it from a
script (`rex do`, see `lib/dash_open.lua`, whose `run` takes extra arguments).

Enter uses the switch logic and guards described in the README, under Keys (focus the live pane,
resume in place in an idle Claude pane, refuse a session live outside Rex, else
a split), with the origin pane as the "last work block".

## CLI and tests

```sh
luajit cli.lua repo=/path/to/repo            # text tree
luajit cli.lua repo=/path/to/repo json=1
luajit cli.lua repo=/path/to/repo expand=1 width=32 filter=text snippets=1
rex do cli.lua repo=/path/to/repo
luajit tests/run.lua                         # tests (golden files in tests/golden)
```

State files live in `~/.config/rex/state/rex-session-tree/`.
The CLI hides prompt snippets of `↺` rows unless `snippets=1`, and shows times
in UTC (the dashboard uses the local zone).
