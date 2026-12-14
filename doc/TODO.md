# TODO

Planned improvements and known gaps. Internals: [DEVELOPMENT.md](DEVELOPMENT.md).

## Index and cache

- [ ] Prune `manifest.json` entries whose transcripts were deleted, and remove
  `projects/<slug>.json` shards whose project folder is gone.
- [ ] Two popups in the same repo write the same shard, and the last writer
  wins. Merge on write if this ever loses data that matters.
- [ ] Sessions whose cwd was moved or removed fall into a separate `cwd:<path>`
  group. Map them back to their repo when possible.
- [ ] Use the stored `fork-context-ref` records to link subagent forks.
- [ ] The first tree with no cache yet appears in about 0.4 s, compared with
  0.3 s before the per-folder split. Look at the `ls` and manifest steps.

## Dashboard UI

- [x] Mouse support: click selects, a second click opens, the wheel scrolls.
- [x] Persist fold state across popups.
- [x] Wrap the info box at word boundaries.
- [ ] Enter on a `↺` rewind branch closes the float, so its `/rewind` hint is
  never seen. Show the hint in the target pane, or keep the float open.
- [ ] Sort subagents by start time (first record or file mtime) instead of by
  agent id.
- [ ] Delete a conversation with a key (e.g. `D`, after a y/n confirmation in
  the footer): remove its transcript `projects/<slug>/<id>.jsonl` and its
  `<id>/` folder (subagents), and its entries in the shard, the manifest and
  `folds.json`. Refuse a live session. Forks and `↪` chains that point to it
  become ghost rows. Check what else Claude Code keeps per session.
- [ ] Check `cmd+shift+j` against Rex's default keymap (`rex keymap` prints
  nothing).
- [ ] Let the action pass `debug=1` and `state=<dir>`.
- [x] An empty `state=` is an error (it used to fall back to the real state
  dir). Only unit tested (`state.check_arg`): do not try it in Rex.

## Switching and in-place resume

- [ ] The screen guard is tuned to Claude 2.1.346. Verify it against the other
  modals: rewind menu, session picker, AskUserQuestion, plan approval.
- [ ] Narrow the race between the final idle check and typing `/resume`.
- [ ] With several Claude panes in a tab, pick the target by focus history
  instead of falling back to a split.
- [ ] Verify in Rex that focusing a live pane in another Rex session switches
  the view.
- [ ] Verify the "live outside Rex" refusal in Rex, and `claude attach` for
  background (`kind: bg`) sessions.
- [ ] Verify docking into another window or Rex session.
- [ ] Fork or resume at a specific message, if Claude's interactive CLI ever
  supports it; `--resume-session-at` currently works only in print mode.

## GitHub integration (deferred from v1)

- [ ] Decorate branch groups with PR number, state and CI status
  (`gh pr list --head <branch>`, cached for a few minutes).
- [ ] Open the PR from a branch group or session.
- [ ] Mark sessions whose branch is merged or deleted as stale.

## Configuration

- [ ] Respect `CLAUDE_CONFIG_DIR`: when it is set in Rex's environment, use it
  as the default Claude data dir instead of `~/.claude`. Today a user who runs
  Claude with a custom `CLAUDE_CONFIG_DIR` sees an empty dashboard.
- [ ] Add an `init.lua` global `REX_SESSION_TREE_CLAUDE_DIR` that the action
  passes to the dashboard as `claude_dir=`, as an explicit override. Today
  `claude_dir=` can only be passed by starting `dashboard.lua` yourself.
- [ ] Make the rex binary path configurable. `init.lua` hardcodes the macOS
  Rex Server path (`~/Library/Application Support/com.superlogical.rex/…/rex`),
  which breaks on Linux or a non-default install. Add a
  `REX_SESSION_TREE_REX_BIN` global, and fall back to `rex` on `PATH` when the
  default path does not exist. `tools/demo.sh` already takes `REX_BIN`.

## Project

- [ ] `tests/run.lua` leaves about 6 `/tmp/rst-test.*` directories per run.
  Remove them at the end of the run.
- [ ] Add a short `CLAUDE.md` for agents: test commands, the `rex.every`
  rule (no `rex.sleep`/`rex.wait`/blocking `rex.exec` in `dashboard.lua`),
  pure modules without `rex.*`, never read `~/.claude/sessions/*.key`, never
  log transcript contents, test only with throwaway sessions and a private
  `state=` dir.
