# AGENTS.md

Orientation for agents working in this repository.

## What this is

A personal macOS configuration repository, deployed by symlinking each component into
place. There is **no installer, no CI, and no formatter or linter configuration**. The
only automated tests are targeted herdr tests under `nvim/tests/` (see Verifying a
change); everything else is verified by running the tool and looking at it.

Which components exist, where each one deploys, and the commands that do it are in
`README.md`. This file does not repeat them.

It is single-machine and deliberately not portable — paths are hardcoded rather than
derived. Do not "fix" one by generalising it unless asked.

## Documentation

Three audiences, three places:

- **`README.md`** (root) — the same project for a human: what the components are, how to
  deploy them, where the docs are.
- **`AGENTS.md`** (this file, root) — the project for an agent: the layout, the conventions,
  and the invariants that are expensive to rediscover. This is the authoritative copy.
- **`CLAUDE.md`** (root) — an import of this file and nothing else. Claude Code reads
  `CLAUDE.md` and **never reads `AGENTS.md`**; the one-line import is the documented bridge,
  so both Claude and the tools that follow the agents.md standard get the same text. Keep
  it content-free — shared instructions belong here, and anything Claude-only goes below
  the import where the other tools will not see it.
- **`docs/<component>/`** — the long-form material, mirroring the top-level directory names
  (`docs/nvim/`, and a directory per component as docs are written). Human-facing; the root
  `README.md` indexes what is there.

Both instruction files must stay at the root: they are found by looking in the working
directory and then every parent, so a copy under `docs/` would never be reached.

A doc is pointed at from the code or section it describes. If you move one, follow the
pointers — `grep -rn '<old path>' .` from the root finds them all.

## Deployment traps

The component list and each one's live path are in `README.md`. What matters when editing:

- **There is no copy or build step** — a file here *is* the live configuration. Most tools
  pick a change up on restart; Alacritty and Neovim reload while running.
- **A fresh clone is not a working setup**, and this file is not a workaround: the symlinks
  are not in the repository.
- **`karabiner/` is the one component not deployed by symlink.** Karabiner-Elements owns the
  live file and rewrites it, so editing the repository copy changes nothing until it is
  re-imported by hand through the app's UI.
- **`fonts/` is copied, not symlinked**, into `~/Library/Fonts`. Editing a TTF here has no
  effect until it is copied again.
- **`zsh/` is reached through `ZDOTDIR`**, set in a real `~/.zshenv` — see the zsh section.

### Two branches, and the files that differ between them

`main` is one machine, `x86` is another. A few files are deliberately different on each —
currently `zsh/dev.zsh` and `zsh/proxy.zsh`. That is a per-branch delta, not drift, so a merge
conflict in one of them is expected and the answer is to **keep your own side**.

`zed/settings.json` is no longer a per-branch delta: its JDK paths are the same on both
branches. Bumping one means picking a build that SDKMAN offers for both arm64 and x64, or the
two machines silently drift apart again.

The mechanism only holds if the marker sits on the value's own line. A comment *block* above
the values does nothing, and does it silently: git conflicts only on lines both branches
changed, so the block lands in the conflict while the values are still taken from the other
side. A trailing comment on the value's line puts that line itself in the conflict. Do not
reason about this — check it in a throwaway clone (`git clone . /tmp/x`, `git merge`, resolve,
read the result back), because the failure looks identical to success.

### Runtime files land inside the repository

Because `zsh/` is `~/.config/zsh` and Neovim's config dir is `nvim/`, programs write their
state into tracked directories: `.zcompdump*`, `.zsh_history`, `.zsh_sessions/` in `zsh/`,
and `lazy-lock.json` in `nvim/`. All are gitignored. Do not commit them, and do not delete
`.zsh_history` to tidy up.

## Component traps

Not an inventory — `README.md` has that. Only the things that are not obvious from reading
a component's files.

### alacritty

- `live_config_reload = true`, so a malformed TOML surfaces in the running window and the
  previous config stays in effect. A reload is not a safe way to test a change.
- **The theme is deliberately off.** Every entry in `[general].import` is commented out, so
  the terminal runs on Alacritty's built-in palette. That is the intended look, not a bug to
  fix. The paths in that list are correct, and `themes/catppuccin/*.toml` are what to
  uncomment to turn one on. An earlier revision had `themes` pasted into the filename, so the
  import failed *silently* — logged at INFO, not ERROR — and produced the very same default
  colours. That is why nothing looked wrong for as long as it did.
- A failed import is quiet by design; `print_events` is not. Turning it on to debug a
  keybinding writes every input event to `$TMPDIR/Alacritty-<pid>.log`, which reached 144 MiB
  before anyone noticed the file existed.

### fonts

`fonts/lilex/` is what Alacritty uses; `fonts/jetbrains/` is tracked but referenced by
nothing here. There is no install script.

### karabiner

What the repository tracks is `karabiner/karabiner_modifications.json`, the rules imported
by hand through Karabiner's UI (Complex modifications → Add) — *not* the live
`~/.config/karabiner/karabiner.json`, which the app owns and rewrites. The rule currently
defined: tapping `left_control` toggles the input source between English and Simplified
Chinese.

### nvim

The bulk of the repository. `docs/nvim/lsp.md` documents the language-server design in
detail — read it before touching anything under `nvim/lua/lsp/`. `docs/nvim/herdr.md`
documents the herdr restore integration.

| Path | What it is |
| --- | --- |
| `nvim/init.lua` | Startup: bootstrap → `require("config"):init()` → user config → plugins. |
| `nvim/config.lua` | **The user config.** `dofile`d, not `require`d, after `cfg` exists. |
| `nvim/lua/config/` | `require("config")` — the framework loader that builds the `cfg` global. |
| `nvim/lua/lsp/` | Language servers. See `docs/nvim/lsp.md`. |
| `nvim/lua/core/` | Builtins: theme, statusline, telescope, autocmds. |
| `nvim/lua/ui/` | UI layer: `select.lua` (compact `vim.ui.select` override), `popup.lua` and `text.lua` floating-window helpers, `info.lua` (`:NeovimInfo` popup), `messages.lua` (auto-clear for errors and notifications). |
| `nvim/lua/core/herdr.lua` | herdr restore entry: reports `nvim -S <session>` and writes a per-instance session; helpers live under `nvim/lua/core/herdr/`. See `docs/nvim/herdr.md`. |
| `nvim/lua/ui/messages.lua` | Global auto-clear for native errors and vim.notify messages (3 s; visible-row checked, history preserved). |
| `nvim/lua/plugins.lua` | lazy.nvim plugin specs. |
| `nvim/snapshots/default.json` | The tracked plugin pin. |
| `nvim/tests/` | Targeted tests for the herdr integration: `herdr_test.lua` (headless unit tests) and `herdr_integration_test.py` (isolated PTY black-box tests). |

`nvim/config.lua` and `nvim/lua/config/init.lua` are different files. So is
`nvim/lua/lsp/config.lua`, whose return value is **deepcopied** into `cfg.lsp`; the user
config mutates `cfg.lsp.*` at runtime instead of editing it. (There is also
`nvim/lua/lsp/jdtls/config.lua`, jdtls-only helpers.)

`cfg.reload_config_on_save` is on, so saving `nvim/config.lua` while Neovim runs reloads
the configuration in place.

Invariants — each of these was learned by breaking it, and the failure shows up far from
the cause:

- **The built-in whitelist in `nvim/lua/lsp/config.lua` (`servers`) is the only enable and
  install source.** Adding a server means adding it there; `nvim/config.lua` must not hold
  the actual whitelist.
- **`nvim/config.lua` is override-only.** It may set per-server config under
  `cfg.lsp.servers.<name>`, including disabling a whitelisted server with `false` or
  `{ enabled = false }`. Missing `cfg.lsp.servers` entries mean "no override", not
  "disabled".
- **A server's declared `filetypes` is the source of truth; configuration only subtracts.**
  Never add a filetype to a server by hand; `cfg.lsp.servers.<name>.filetypes` is ignored
  (only `skipped_filetypes` may subtract filetypes). There is no per-filetype exclude
  mechanism — do not reintroduce one.
- **Install set = enable set**, both computed from `filetypes.effective(s)` and gated by
  `filetypes.is_allowed(s)`. Do not introduce a second list that can drift.
- **Only mason-shipped servers take part.** Do not restore a "no mason package, so assume
  it is installed" fallback — it enables ~112 servers nobody asked for, and the ones whose
  command resolves (`npx`, `node`, `python`) really are spawned.
- **Unwanted servers go outside the whitelist or disabled via `cfg.lsp.servers`.** Removing
  one from the whitelist or disabling it stops it running but does not uninstall the
  package; `:MasonUninstall <package>` does.
- Comments under `nvim/lua/lsp/` record non-obvious reasons deliberately. Keep them true
  when changing the code beneath them.

Smaller things that cost time to rediscover:

- `:NeovimInfo` is the LSP status popup. `:LspInfo` no longer exists — nvim-lspconfig 2.x
  removed it, and the only surviving reference in this config sets a window border.
- Global helpers (`get_config_dir`, `get_runtime_dir`, `join_paths`, `reload`,
  `require_clean`) are defined in `nvim/lua/bootstrap.lua` and never imported.
- `nvim/lua/lsp/null-ls.lua` (formatters and linters) and `nvim/lua/ui/info.lua` (rendering
  them) are a separate system from the language-server machinery.
- **jdtls 1.63.0 cannot import a Gradle 9 project** with default settings: Buildship's
  annotation-processor sync fails with "Resolution of the configuration ... was attempted
  without an exclusive lock". The jdtls provider sets
  `settings.java.import.gradle.annotationProcessing.enabled = false`.
- **`jdt://` decompile buffers are `buftype=nofile` and share one `BufReadCmd` handler**
  registered once by the jdtls provider; it picks the client per URI/source buffer. The
  provider's `root_dir` declines `jdt://` file names — `vim.fs.root` treats them as
  `uv.cwd()` and would start a second jdtls on the repository root.
- **kotlin_language_server** picks a Java 11..21 SDKMAN runtime via `cmd_env.JAVA_HOME`
  (the Mason launcher otherwise uses the shell's Java 8 / `current`, and Java 25 crashes
  its Kotlin compiler), enables `settings.kotlin.scripts`, and refreshes the workspace
  folder after `on_init` so the compiler is rebuilt after script settings arrive. Details
  in `docs/nvim/lsp.md`.
- **nvim-mybatis starts on every Java buffer with a Gradle/Maven module root.** Its guard
  lives in the plugin (`jiangwenqiang/nvim-mybatis`, `lua/nvim-mybatis/detect.lua`, pinned
  by `nvim/snapshots/default.json`): Java auto-attach requires MyBatis evidence in the
  buffer, build files, module Java/XML sources, or a mapper XML (so transitive dependencies
  with actual usage still work); non-MyBatis Java buffers show only `jdtls`. The plugin's
  docs/help/tests live in its own repository; run `./scripts/check.sh` there after touching
  it.
- A fresh `nvim .` installs missing plugins during `plugin_loader.load`, before Neovim
  reads file arguments. Lazy's install float would otherwise steal focus, skip directory
  `BufEnter`, and leave the first launch on Netrw without lir/nvim-tree until restart.
  `plugin_loader.load` closes that view and waits for its window to close, and
  `_dir_opened` also dispatches `FileOpened` if `BufWinEnter` did not run first.

### tmux

The status line shells out (`tmux-mem-cpu-load`, `uptime`, and the cwd block's `awk`). A
binary that is missing leaves a blank segment rather than an error, so a blank segment is
the symptom to look for — not a crash.

`#(...)` in a format is an **asynchronous job**: the first expansion renders it as empty and
the line is redrawn when the command returns. The status bar hides this; nothing else does.
`tmux display-message -p '#{T:status-left}'` prints that empty first pass and keeps printing
it no matter how many times it is called, because that path never fills the job cache — so a
status-line block cannot be verified through `display-message`, and a blank reading there is
evidence of nothing. Two readings that are real: watch the attached client redraw, or have
the `#()` append to a file and give the bar something to redraw for.

An isolated `-L` server has no client, and with no client the line is never drawn — so
nothing in it ever runs. Attach a pty first (`script -q /dev/null tmux -L <name> attach -t
<session>`) or the probe proves nothing either way.

### zed

Zed writes into `zed/prompts/`, `zed/conversations/` and `zed/themes/`, all gitignored —
local state, not configuration. Do not commit them, and do not treat them as lost config
when they are absent.

- **jdtls pin is user config, not a hardcoded fallback, and points outside the repo.**
  `nvim/config.lua` sets `cfg.lsp.jdtls.version = "1.63.0"`; defaults live in
  `lsp/config.lua` as an empty `jdtls = {}` table. With a version set, Neovim uses
  `~/.local/opt/jdtls/<version>` (shared with Zed's 1.63.0 copy) and
  `lsp/manager.lua`'s `pinned_installs` checks it with
  `lsp.jdtls.config.is_installed(config.pinned_root(version))` and delegates a missing
  install to `lsp.jdtls.install`. With `version` unset, jdtls falls through to Mason's
  normal installed/install path and `lsp.jdtls.config.get_root()` returns Mason's package
  directory. The installer reads `milestones/<version>/latest.txt`, downloads that
  tarball, extracts to staging, validates the layout, sets `bin/jdtls` executable and
  renames it into place; an existing incomplete directory is not overwritten. Invalid
  versions are warned by `filetypes.validate()` and ignored (falling back to Mason).
  Mason's current jdtls package is 1.64.0, whose snapshot URL returns 404, and 1.64.0
  registers the `JavaSE/compact*` execution environments, which makes m2e map every Java 8
  project to compact3 (m2e-core#2273); 1.63.0 predates that. Zed's extension does **not**
  fall back to its managed download: if the path is missing and Neovim has not
  provisioned it, Zed's language server fails to start.
- **Neovim's lombok download comes from Maven Central** (`lombok.lua` changed off
  `projectlombok.org`, which stalled through the local proxy). The version is user config
  `cfg.lsp.jdtls.lombok_version` (default `"latest"` in `lsp/config.lua`, explicitly set
  in `nvim/config.lua`): `"latest"` resolves `<release>` from
  `https://repo1.maven.org/maven2/org/projectlombok/lombok/maven-metadata.xml`, caches it
  for 24h in `<root>/lombok/.latest-version`, and downloads `lombok-<version>.jar`; a
  concrete version like `"1.18.48"` or `"nightly"` is used directly. If metadata cannot
  be fetched, `"latest"` reuses an existing valid jar, else falls back to
  `M.FALLBACK_VERSION = "1.18.48"`. Downloads go to a `.part` file and are zip-tested
  with `unzip -tqq` before being renamed, so an interrupted download cannot leave a
  partial `lombok-*.jar` that later starts jdtls with
  `Error opening zip file or JAR manifest missing`.
- The `JavaSE-1.8` runtime must be `8.0.512.0-fx+9-zulu` (Zulu **with JavaFX**). Java 8
  projects importing `javafx.util.Pair` need `jfxrt.jar`, and Temurin has no arm64 macOS
  JDK 8.
- Setting up another machine (the `x86` branch): `sdk install java
  8.0.512.0-fx+9-zulu`, then merge `main` — keeping the `x86` side of `zsh/dev.zsh` and
  `zsh/proxy.zsh`. With the pin set in `nvim/config.lua`, Neovim's jdtls installer fetches
  1.63.0 on the first Java file (extracting the tarball by hand into
  `~/.local/opt/jdtls/1.63.0` is equivalent and needed upfront only for Zed alone). The
  tarball is arch-independent: `bin/jdtls.py` always uses `config_mac` and launches the
  Equinox launcher jar.
- **Project-level jdtls Maven settings belong in `initialization_options`, not
  `settings`.** m2e starts importing during `initialize`, while `workspace/configuration`
  arrives later; a `settings`-only `userSettings` therefore produces "Missing artifact"
  markers on the first import. The `jdtls` snippet in `zed/snippets/snippets.json` emits
  the correct shape.

### zsh

Not deployed by symlinking dotfiles. `~/.zshenv` is a real file whose only job is:

```sh
export ZDOTDIR="$HOME/.config/zsh"
```

`~/.config/zsh` is a symlink to `zsh/`, so zsh then reads `zsh/.zshenv`, `zsh/.zprofile` and
`zsh/.zshrc` from here. `zsh/.zshrc` sources, in order: `oh-my.zsh` (oh-my-zsh, theme
disabled), `base.zsh` (EDITOR, locale, PATH), `functions.zsh`, `completions.zsh`,
`plugins.zsh` (edit-command-line, zoxide, starship), `proxy.zsh`, `dev.zsh` (SDKMAN, NVM,
pnpm, newest uv-managed CPython), and finally `ai.zsh` if present (gitignored).

There is also a `~/.zshrc` on this machine, owned by root, containing one line. `ZDOTDIR`
shadows it, so it is **never read** — do not put anything there expecting it to run.

`dev.zsh`'s SDKMAN block carries a "THIS MUST BE AT THE END OF THE FILE" comment but sits at
the top of the file, and `dev.zsh` is not the last thing `.zshrc` sources. If SDKMAN
behaves oddly, that discrepancy is the place to look.

## Conventions

- Comment language varies by component and is worth matching: `zsh/` is commented in
  Chinese, `nvim/` in English, `alacritty/` uses ASCII-art section banners, `tmux/` is
  plain English.
- Indentation is not uniform either: most of `nvim/lua/` uses 2 spaces, but
  `nvim/lua/lsp/providers/jdtls.lua` uses 4. Match the file you are in.
- Commit messages are English and imperative. Some use Conventional Commits prefixes
  (`feat(nvim):`, `refactor:`, `chore:`); many are plain ("Update dev.zsh").
- Gitignored, local-only: `.DS_Store`, `lazy-lock.json`, `.zcompdump*`, `.zsh_history`,
  `zsh/ai.zsh`, `.claude-code.zsh`, `zed/{prompts,conversations,themes}/`.

## Verifying a change

Except for the targeted herdr tests below, there is no harness to run. Do not report a
change as verified on the strength of a command that exited 0 — there is no such command
for the rest of the repo, and the Makefile inside `nvim/` is not usable: its targets
reference a `utils/` directory that is not here, `style-lua` wants a `.stylua.toml` that
does not exist, and neither `stylua` nor `luacheck` is installed.

- **nvim** — run it headless and assert on real state. Pass a real file when the behavior
  depends on opening a file or filetype; `lsp.setup()` itself runs on `User LazyDone` during
  startup before file arguments are read. `docs/nvim/lsp.md` has a probe template. For the
  herdr integration, run both `nvim --headless -u NONE -l nvim/tests/herdr_test.lua` and
  `python3 nvim/tests/herdr_integration_test.py`; both use temporary directories only.
- **zsh** — `zsh -n zsh/<file>` parses without executing, and is clean for every file here.
  There is no equivalent one-liner for the whole startup: `zsh -i -c exit` reports
  `can't change option: zle` and exits 1, because `plugins.zsh` calls `zle -N` and a shell
  without a tty has no zle. That is an artifact of the invocation, not a fault in the
  config — open a terminal window instead, and read what it prints.
- **tmux** — `tmux source-file ~/.config/tmux/tmux.conf` against a running server. It is
  not a dry run; it applies to that server immediately.
- **alacritty** — reloads live; watch the window rather than a command.
- **zed, karabiner** — no CLI check. Restart the app, or re-import for Karabiner.
