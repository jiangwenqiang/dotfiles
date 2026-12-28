# Restoring nvim after a herdr restart

herdr restores workspace, tab and pane layout, split sizes, focus, cwd and agent
sessions. A plain `nvim` is not an agent, so without help it is simply gone after a
reboot or a forced exit. This integration reports a per-instance `nvim -S <session>`
resume command to herdr, so the restored pane starts nvim again.

Implementation: the entry point is `nvim/lua/core/herdr.lua`, loaded as a builtin
from `nvim/lua/core/builtins/init.lua`. Its internal modules live under
`nvim/lua/core/herdr/`:

- `ignore.lua` — transient-buffer and sensitive-path rules;
- `paths.lua` — session directory, path canonicalization and ownership checks;
- `state.lua` — reading herdr's persisted `session.json` files;
- `client.lua` — `herdr pane get` / `report-agent` process protocol;
- `session.lua` — atomic `:mksession` writing and orphan cleanup;
- `util.lua` — small shared helpers.

The entry point owns setup, timers, autocmds, commands and `M.status()`.

## Scope

Restored:

- the buffer list, window layout, tab pages, folds, window sizes and cwd that were
  saved while nvim was running;
- one session per nvim instance, so several nvim panes can be restored independently.

Not restored:

- unsaved buffer contents — `:mksession` does not save them;
- terminal buffers, quickfix/prompt buffers and transient files (see below);
- anything after a clean `:q`: herdr clears the resume when the pane returns to an
  idle shell. That is deliberate; only a forced exit or a reboot is restored.
- lir / nvim-tree directory buffers. `mksession` writes a directory buffer as
  `enew` (and a `badd` entry), so the restored window is blank rather than a
  directory listing. Reopen it with `-`/`<CR>` or `:Lir`.

## How it starts

`M.config()` runs during startup but does nothing unless all of these hold:

- `HERDR_ENV=1`;
- `HERDR_BIN_PATH` and `HERDR_PANE_ID` are present and `HERDR_BIN_PATH` is
  executable;
- nvim has a UI (a `--headless` nvim inside herdr is ignored);
- `$NVIM` is empty, so a nested nvim (`:terminal`, `:!nvim`) cannot overwrite the
  outer pane's resume;
- `vim.g.herdr_session_enabled` is not `false`.

The check is deferred to `VimEnter` so the user config has run. Outside herdr
nothing is written, spawned or reported.

Before touching the pane, it runs `herdr pane get <pane>` and skips when the pane
already belongs to another agent (Claude, Codex, ...). The report is a custom-agent
report:

```
herdr pane report-agent <pane> --source nvim --agent nvim --state unknown \
  --seq <ms> -- nvim -S <session>
```

`--state unknown` holds the resume slot without claiming that an agent is idle or
working, so starting nvim does not produce agent notifications.

## Session files

Directory: `stdpath("state")/herdr`, normally
`~/.local/state/nvim/herdr`. It is created `0700`; every session file is written
atomically and chmodded `0600`.

Name: `nvim-<pid>-<os.time>-<usec>.vim`. When herdr restores a pane it runs
`nvim -S <file>`; the new instance recognises its own file in `vim.v.argv` and
reuses it instead of creating another one. A `-S` path that is not a regular,
user-owned file directly inside the state directory is ignored, so a user's own
`-S` session is never overwritten.

`sessionoptions` is narrowed to:

```
blank,buffers,curdir,folds,help,tabpages,winsize
```

`terminal`, `globals`, `options` and `localoptions` are excluded on purpose:
terminal contents and unrelated globals do not belong in a session file, and
`buffers` is kept so the restored instance still has the other open files.

## Saving

- One second after a structural change (`BufEnter`, `BufWinEnter`, `BufWritePost`,
  `BufDelete`, `BufWipeout`, `TabEnter`, `WinEnter`, `DirChanged`, `VimResume`,
  `FocusGained`), the session is rewritten. The debounce collapses a burst into one
  `mksession` call.
- A 30-second heartbeat rewrites it even if no event fired, so a forced exit loses
  at most about half a minute of layout changes (never buffer contents).
- `VimLeavePre` saves once more and stops both timers.

If any valid buffer is transient, the whole save is skipped and the previous
session file is left alone. Transient means:

- nvim was started with stdin (`-`, `StdinReadPre`, or a tty stdout with a piped
  stdin);
- a buffer has `buftype` `terminal`, `quickfix` or `prompt`;
- a buffer's filetype is `gitcommit`, `gitrebase`, `jj`, `crontab`, `sudoers` or
  `pass`;
- a buffer's basename is `COMMIT_EDITMSG`, `MERGE_MSG` or `git-rebase-todo`, or
  matches `^claude%-prompt%-`;
- a buffer path starts with `/tmp/`, `/private/tmp/`, `/var/folders/`,
  `/private/var/folders/`, `/dev/shm/` or `$TMPDIR`.

This is why a `git commit` editor or an agent prompt file is never resurrected.

## Cleanup

On startup, before writing the new session, old files are pruned:

- `*.tmp.*` leftovers older than one hour are deleted;
- a session file is deleted only when its PID is dead, it is older than seven days,
  it is not the file about to be used, and no `session.json` in herdr's state points
  at it (including named sessions under `sessions/*/session.json`).

If herdr's state cannot be read, pruning does nothing. That is intentional: a file
that looks orphaned may still be the target of a pending restore.

## Configuration

Set these before `VimEnter` (normally in `nvim/config.lua`):

```lua
-- Turn the integration off for this instance.
vim.g.herdr_session_enabled = false

-- Add to the built-in ignore lists. Any buffer matching skips the whole save.
vim.g.herdr_session_ignore = {
  filetypes = { "gitcommit" },
  basenames = { "secrets.txt" },
  prefixes = { "/Users/me/private/" },
}
```

`:HerdrSessionStatus` prints the pane, session file, timer state, skip reason and
the last save/report result. `:HerdrSessionReport` re-sends the resume command.

## Verifying

Automated unit tests run headless and use only temporary directories:

```sh
nvim --headless -u NONE -l nvim/tests/herdr_test.lua
```

The black-box integration tests launch nvim in a PTY with an isolated HOME,
state directory, herdr config root and a fake `herdr` executable:

```sh
python3 nvim/tests/herdr_integration_test.py
```

Inside a herdr pane:

```vim
:HerdrSessionStatus
```

Expected: `in_herdr: true`, `setup: true`, a session file under
`~/.local/state/nvim/herdr`, `last_report: code=0`.

The live API snapshot (`herdr api snapshot`) does not expose `agent_resume` in
herdr 0.9.5. The persisted state does:

```sh
jq -r '.. | objects | select(.agent_resume? != null) | .agent_resume' \
  ~/.config/herdr/session.json
```

For a forced-exit test, do not stop the running server; use a throwaway named
session (`herdr --session probe`), report a harmless command such as `touch
/tmp/probe-ok`, restart that session and check the file appears. A clean `:q` in a
real pane should remove the resume after a few seconds; that is herdr's idle-shell
safety net, not this module.

## Known limits

- A pane that already belongs to an agent is skipped; nvim inside a Claude/Codex
  pane is not claimed.
- A session is not saved while a transient buffer exists, even if other buffers
  are stable.
- `herdr pane report-agent` failure is recorded in `:HerdrSessionStatus` but is not
  retried. The next save still happens; only the resume command is missing.
- `seq` is a wall-clock millisecond value. A backwards clock jump can make herdr
  reject a report.
