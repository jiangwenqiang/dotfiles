# dotfiles

My macOS setup, tracked in git: terminal, shell, editor, multiplexer, prompt, keyboard and
fonts. Everything is deployed by symlink, so a file in this repository *is* the live
configuration — there is no build step and no copy.

It is single-machine and deliberately not portable. `/Users/hermes` is hardcoded in
`zed/settings.json` (Java runtimes), `zsh/dev.zsh` (`PNPM_HOME`) and a comment in
`alacritty/alacritty.toml`.

## What's in here

| Directory | What it configures | Deployed to |
| --- | --- | --- |
| [`alacritty/`](alacritty/) | Terminal — Catppuccin Mocha, Lilex Nerd Font Mono, live reload | `~/.config/alacritty` |
| [`nvim/`](nvim/) | Editor — lazy.nvim, LSP/formatting | `~/.config/nvim` |
| `nvim/.ideavimrc` | IdeaVim keybindings | `~/.ideavimrc` |
| [`fonts/`](fonts/) | Lilex and JetBrains Nerd Fonts | *copied* into `~/Library/Fonts` |
| [`karabiner/`](karabiner/) | Left-Control toggles EN/中文 input source | *imported by hand* |
| [`starship/`](starship/) | Prompt — initialised from `zsh/plugins.zsh` | `~/.config/starship.toml` |
| [`tmux/`](tmux/) | Prefix `C-a`, status line | `~/.config/tmux` |
| [`herdr/`](herdr/) | Terminal workspace manager for AI coding agents — prefix `C-a` | `~/.config/herdr/config.toml` |
| [`zed/`](zed/) | Editor — vim mode, Java runtime list | `~/.config/zed` |
| [`zsh/`](zsh/) | Shell — oh-my-zsh, zoxide, starship, SDKMAN, NVM, uv | `~/.config/zsh` |

## Deploying

There is no installer — a fresh clone is not a working setup. The symlinks are made by
hand. Most are directory-level:

```sh
ln -s ~/path/to/dotfiles/alacritty  ~/.config/alacritty
ln -s ~/path/to/dotfiles/nvim       ~/.config/nvim
ln -s ~/path/to/dotfiles/tmux       ~/.config/tmux
ln -s ~/path/to/dotfiles/zed        ~/.config/zed
ln -s ~/path/to/dotfiles/zsh        ~/.config/zsh
ln -s ~/path/to/dotfiles/starship/starship.toml ~/.config/starship.toml
ln -s ~/path/to/dotfiles/nvim/.ideavimrc        ~/.ideavimrc
ln -s ~/path/to/dotfiles/herdr/config.toml      ~/.config/herdr/config.toml
```

herdr is linked at the file, not the directory: `~/.config/herdr` also holds the running
server's own state (`herdr.sock`, logs, `session-snapshots/`), and a directory symlink would
make herdr write all of that into this repository. Keybinding changes apply to a running
server with `herdr server reload-config`; `herdr config check` validates the file.

Two components are not symlinked at all:

- **fonts** — copy the TTFs from `fonts/lilex/` into `~/Library/Fonts`.
- **karabiner** — Karabiner-Elements owns `~/.config/karabiner/karabiner.json` and rewrites
  it, so the repository tracks only `karabiner_modifications.json`. Import it through the
  UI (Complex modifications → Add); editing the file alone changes nothing.

zsh needs one more piece, because its config dir is not read by default:

```sh
echo 'export ZDOTDIR="$HOME/.config/zsh"' > ~/.zshenv
```

## Java in Zed and Neovim (jdtls)

`zed/settings.json` pins jdtls to **1.63.0** through
`lsp.jdtls.settings.jdtls_launcher` and keeps its workspace in
`~/Library/Caches/jdtls/1.63.0`. Neovim is pinned by
`cfg.lsp.jdtls.version = "1.63.0"` in `nvim/config.lua`: it uses the same
`~/.local/opt/jdtls/1.63.0` path instead of Mason's jdtls package. Removing that line
lets Neovim use Mason's jdtls package again. Mason's current package is 1.64.0, whose
snapshot URL returns 404, and 1.64.0 registers the `JavaSE/compact*` execution
environments, which makes m2e map every Java 8 project to compact3 (m2e-core#2273); 1.63.0
predates that registration.

When `cfg.lsp.jdtls.version` is set, Neovim downloads that milestone's official tarball
into `~/.local/opt/jdtls/<version>` automatically the first time a Java file triggers
jdtls, so no manual install is needed for Neovim. Zed's extension does not fall back to
its managed download when `jdtls_launcher` is set, so either let Neovim install the shared
copy once or run these commands before using Zed:

```sh
# JavaFX build of Zulu 8 — the JavaSE-1.8 runtime needs jfxrt.jar
sdk install java 8.0.512.0-fx+9-zulu

# official 1.63.0 milestone build
mkdir -p ~/.local/opt/jdtls/1.63.0
BUILD=$(curl -s https://download.eclipse.org/jdtls/milestones/1.63.0/latest.txt)
curl -L -o /tmp/jdtls-1.63.0.tar.gz \
  "https://www.eclipse.org/downloads/download.php?file=/jdtls/milestones/1.63.0/${BUILD}"
tar -xzf /tmp/jdtls-1.63.0.tar.gz -C ~/.local/opt/jdtls/1.63.0
chmod +x ~/.local/opt/jdtls/1.63.0/bin/jdtls
```

The tarball is the same on arm64 and x64: `bin/jdtls.py` always uses `config_mac` and
launches the Equinox launcher jar, not the native executable. Neovim's jdtls provider
downloads Lombok into `<root>/lombok/` from Maven Central if no matching jar is present.
`cfg.lsp.jdtls.lombok_version` in `nvim/config.lua` selects the version: `"latest"`
(the default, resolved from Maven Central metadata and cached for 24h), a pinned version
such as `"1.18.48"`, or `"nightly"`.

When moving to the `x86` branch, install Java first (and let Neovim fetch jdtls, or run
the steps above), then merge `main` (keeping the `x86` side of `zsh/dev.zsh` and
`zsh/proxy.zsh`). Until then the Java language server will fail to start on that machine.

## Documentation

Longer write-ups live in [`docs/`](docs/), one directory per component:

- [`docs/nvim/lsp.md`](docs/nvim/lsp.md) — how language servers are chosen, enabled and
  installed.
- [`docs/nvim/input-source.md`](docs/nvim/input-source.md) — the per-buffer macOS input
  source handling.
- [`docs/nvim/herdr.md`](docs/nvim/herdr.md) — how nvim reports a restorable session to
  herdr after a forced exit or reboot.

Components without an entry are small enough to read directly. New docs go in
`docs/<component>/`, and get added to this list.

`AGENTS.md` covers the same repository for AI agents: the layout of the larger components,
the conventions, and the traps that are expensive to rediscover — the things that are not
obvious from reading a component's files. **The tables above are the canonical list** of what
exists and where it deploys; `AGENTS.md` points here rather than repeating them. It is worth
a read even if you are not an agent.
