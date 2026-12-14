# Development

Internals of rex-session-tree. For installation and usage see the [README](../README.md).

## How it works

`dashboard.lua` (started by `rex do` inside the layer) resolves the origin
pane's folder to its repo, scans the transcripts itself and shows the tree at
once with a "scanning..." note. Only the repo's project folders are read: the
cache is split per Claude project folder (the "slug", the folder name under
`~/.claude/projects`; see below), and the popup loads the shards of the folders
that the manifest lists for the repo, plus the folders whose slug starts with
the slug of the repo folder or of the origin cwd (the slug is lossy, so this is
a guess; `dash.repo_slugs`). A warm start reads the manifest, `repos.json` and
those shards only. Nothing runs after the dashboard closes (the commands it
started are killed on close, and Rex stops them if the pane is closed from
outside).

### Cache layout

```
state/rex-session-tree/
  manifest.json          { version, claude_dir, sessions: {sessionId -> slug},
                           slugs: {slug -> {repos: [repoKey...]}} }
  projects/<slug>.json   one shard per folder: index:dump(slug) (offsets,
                         sizes, mtimes, summaries, subagent metas)
  repos.json             cwd -> repo key
```

Code: `lib/cache.lua` (manifest, shards, save plan), `lib/index.lua`
(`slugs` option of scans, `dump(slug)`/`load(data, slug)`, dirty tracking per
slug), `lib/state.lua` (stores), `lib/json.lua` (`encode` sorted for golden/CLI
output, `encode_fast` = `rex.json.encode` inside Rex for cache files; it falls
back to `encode` under luajit).

- Cross-repo references: when a loaded session has a fork parent or
  continued-in target that is not loaded, the manifest says which folder holds
  it; that shard is loaded lazily (a task), or, when it has no entry, just that
  transcript is read. A session the manifest does not know stays a ghost
  "missing" row. Lazily loaded folders are not scanned.
- Unknown folders (not in the manifest): once per choice of folders, one `ls`
  of `projects/`. Names that could belong to the repo join the scanned folders;
  the others only get their session ids (file names, nothing read) registered
  in the manifest, so a parent there can be found later.
- Saving (every 30 s while dirty, not within 300 ms of a key, and at close):
  one file per call, only changed shards (`idx.dirty`), the manifest when its
  content changed, `repos.json` when a cwd was resolved. All writes are atomic
  (temp and rename). Two dashboards write only their own shards; the manifest
  is merged with the one on disk right before writing (union, this process's
  changes win per key). A shard changed by two dashboards at once is
  last-writer-wins (it is regenerable).
- Migration: if `index-cache.json` (version 2) exists and there is no
  manifest, it is split once into shards and a manifest (using `repos.json`
  for the repos), then deleted, so cross-repo parents resolve at once; an
  unusable old file is just deleted and everything is rebuilt. The cache
  version is 3; a manifest or shard of another version is ignored.
- Caveats: manifest `sessions` entries of deleted transcripts are not pruned;
  the CLI does not use the cache (always a full blocking scan).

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

### Mouse and folds

- Mouse: `lib/tui.lua` turns mouse reporting on in `enter` and off in `leave`
  (also when the block is closed from outside: `block_closed` for its own
  block). `escape()` parses `ESC [ < b ; x ; y M|m` into an event table that
  `poll_keys` hands to `on_mouse` instead of `on_key`. `lib/mouse.lua` (pure)
  has `parse`, `row_at` and `decide` (click, fold glyph, double click, wheel);
  `dash.frame` returns `geo` (top line, body height, tree width, scroll) and
  `render.marker_col` gives the glyph column, so the hit map follows the
  two-column layout, narrow widths, scrolling and the footer height. Clicks are
  ignored while the rows are stale (a frame has not been drawn since a fold).
- Folds: `lib/folds.lua` (no `rex.*`). `folds.json` is
  `{ repoKey: { nodeKey: true|false } }`, deviations from the defaults only
  (`a:` subagents and `e:` earlier folded). Node keys are the render row keys
  (`g:<branch>`, `n:<session>`, `a:<session>`, `e:<session>`,
  `x:<session>:<agent>`, `s:<session>:<earlier>`, `b:<session>:<edit uuid>`).
  A chain is keyed by its head, so when a chain grows its fold state resets.
  `dashboard.lua` works on the live table of the current repo, marks the save
  dirty when it differs from what was loaded, and the save plan has a `folds`
  item: it prunes keys not in the (complete, not scanning) tree, caps at 400
  per repo and 2000 total, and merges per repo into the file as it is on disk,
  so popups in different repos do not clobber each other (two popups in the same
  repo: last writer wins).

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

State files (manifest, per-folder shards, repos.json, folds.json) live in `~/.config/rex/state/rex-session-tree/`.
`state=<dir>` replaces that folder (an empty value is an error, never the real
dir); always test with a private one.
`claude_dir=<dir>` (dashboard argument; the CLI has `--claude-dir`) replaces
`~/.claude`: transcripts are read from `<dir>/projects` and the live map from
`<dir>/sessions/<pid>.json` (never the `*.key` files). An empty value is an
error, like `state=`. Together with `state=` it gives a dashboard that sees
none of the real data.
The CLI hides prompt snippets of `↺` rows unless `snippets=1`, and shows times
in UTC (the dashboard uses the local zone).

## Screenshot / demo

`tools/demo.sh` builds a made-up setup for the README screenshot under
`/tmp/rst-demo` (`RST_DEMO_DIR`, must start with `/tmp/rst-demo`), recreated on
every run: a git repo `acme-api` (branches `main`, `feat/rate-limiting`,
`fix/login-redirect`), a Claude data dir generated by `tools/demo_gen.lua`
(forks, a fork of a fork, a `↪` chain of three, a `↺` edit branch, subagent
metas with one unfinished) and a private state dir. It opens a Rex tab
"rex-session-tree demo" in the current Rex session: a work pane in the repo, two
panes running `exec -a claude sleep 86400` with matching
`<claude_dir>/sessions/<pid>.json` files (one `busy`, one `idle`, so `●` and
`○` show), and the dashboard float opened by `tools/demo_open.lua` (through
`lib/dash_open.lua`) with `claude_dir=` and `state=`. The subagent group is
pre-opened through `folds.json` and the busy session is selected.

```sh
tools/demo.sh          # create and open; prints the capture of the dashboard
tools/demo.sh clean    # close the tab, kill the two processes, delete /tmp/rst-demo
RST_DEMO_DEBUG=1 tools/demo.sh   # also writes dashboard-debug.log in the state dir
```

The app only sizes the panes of the tab it shows, and the float is sized from
the origin pane, so the script shows the new tab for a moment (needs the Rex
app; `client.tab.goto`) and goes back to the previous tab afterwards
(`RST_DEMO_STAY=1` stays on the demo tab). Select the tab by hand to take the
screenshot. Nothing is committed and the real `~/.claude`, `~/.config/rex` and
state dir are not touched.
