# Language server handling

How this config decides which language servers exist, which ones run, and when they get
installed. Paths are relative to the repository root.

## The one rule

A server declares the filetypes it handles. Neovim matches a buffer's filetype against that
list verbatim, so **the server's own declaration is the source of truth** and the
configuration only ever subtracts from it. There is no way to add.

```
declared(s)  = the `filetypes` in nvim-lspconfig's lsp/<s>.lua, read off the runtimepath

effective(s) = declared(s)
               − everything,        when s ∉ built-in whitelist (lsp/config.lua `servers`)
               − everything,        when s is disabled by `cfg.lsp.servers[s]`
                                    (`false`, or a table with `enabled = false`)
               − everything,        when s is out of scope   (mason ships no package)
               − every filetype    in skipped_filetypes
```

`effective(s)` is the single source of truth. It is the set of filetypes a server attaches
to **and** — because the install queue is built by walking it — the set it will be installed
for. **Install set = enable set.** There is no second list to keep in sync.

`cfg.lsp.servers` is a sparse override map, not the whitelist: a server with no entry there
is allowed as long as it is in the built-in whitelist. Entries provide per-server
configuration and can opt out with `false` or `enabled = false`. There is no per-filetype
exclude mechanism.

## Where the pieces live

| Path | Responsibility |
| --- | --- |
| `nvim/lua/lsp/config.lua` | Framework defaults: the built-in server whitelist (`servers`), `skipped_filetypes`, installer setup, buffer mappings/options. Consumed as `cfg.lsp`. |
| `nvim/lua/lsp/filetypes.lua` | The mapping itself: `declared`, `effective`, `is_allowed`, `servers_for(ft)`, `validate()`, `reset()`, and the `in_scope` hook. |
| `nvim/lua/lsp/manager.lua` | Enables and installs. `is_managed`, `is_installed`, `setup()`. Merges provider config, then the user's `cfg.lsp.servers[name]` override. The only module that knows about mason. |
| `nvim/lua/lsp/init.lua` | Entry point. `common_capabilities` / `common_on_attach` / `common_on_init` / `common_on_exit`, and `setup()` which calls the manager. |
| `nvim/lua/lsp/providers/*.lua` | Per-server overrides, merged over the defaults by `manager.resolve_config()`. `jdtls`, `jsonls`, `lua_ls`, `tailwindcss`, `vuels`, `yamlls`. |
| `nvim/lua/lsp/jdtls/*` | jdtls-only helpers: `config.lua` (paths, markers, root resolution, workspace dir), `lombok.lua`, `decompile.lua`, `cursor.lua` (Java type cursor on initial open), `copy.lua` (Java copy helpers; registers `<leader>ly` buffer-locally on `FileType java` to copy the fully qualified name under the cursor, so it reports "not attached" while jdtls is still starting). |
| `nvim/lua/lsp/inlay_hints.lua` | Generic inlay hints helpers: `setup` registers `<leader>lh` buffer-locally; `common_on_attach` calls it for servers advertising `textDocument/inlayHint`, and the jdtls provider calls `enable`/`setup` because JDT LS registers that capability dynamically after initialize. |
| `nvim/lua/lsp/document-symbols.lua` | Async Telescope picker for `textDocument/documentSymbol`, using the shared symbol row layout. |
| `nvim/lua/lsp/locations.lua` | Async Telescope pickers for `textDocument/references`, `textDocument/definition` and `textDocument/implementation`. |
| `nvim/lua/lsp/picker.lua` | Shared open-immediately Telescope picker plumbing for LSP requests: shows a `Loading...` prompt title while waiting, loads results asynchronously (once and cached, or debounced per prompt), and filters the cached entries on later prompt edits. |
| `nvim/lua/lsp/workspace-symbols.lua` | Async, debounced Telescope picker for `workspace/symbol` built on `lsp.picker`; skips empty queries and falls back to another buffer's client. |
| `nvim/lua/lsp/symbol-layout.lua` | Shared symbol entry maker/display: content-aligned name, type and optional path columns sized to the result window. |
| `nvim/lua/lsp/null-ls/*` | Formatters, linters and code actions. A separate system from the above. |
| `nvim/lua/core/info.lua` | The `:NeovimInfo` popup, including the automatic-LSP section. |
| `nvim/config.lua` | **The user config** (`dofile`d, not `require`d). Override-only: per-server settings and disables in `cfg.lsp.servers.<name>`. It does not hold the whitelist. |

## Enable and install

`lsp.setup()` runs once per session — `manager.setup()` walks every server on the
runtimepath and, for each one in the built-in whitelist that is allowed and has a non-empty
`effective`:

- **already installed** → `vim.lsp.config(name, config)` then `vim.lsp.enable(name)`, and
  Neovim attaches it to matching buffers by itself;
- **not installed** → recorded under each of its effective filetypes in a `pending` table.

A `FileType` autocmd (augroup `NvimLspAutomaticInstall`) then installs `pending[ft]` the
first time a file of that type is opened, and activates the server once the install
finishes. That is what makes **a server outside the whitelist or trimmed from a filetype
never get installed for it either** — the queue is built from `effective`, so it is not in
it.

`activate()` replaces `config.filetypes` when the list was trimmed, because
`vim.lsp.config()` replaces array values rather than merging them. The per-server override
in `cfg.lsp.servers[name]` is merged over the provider config with its control fields
(`enabled`, `filetypes`) stripped — `filetypes` always comes from the server declaration.

### Startup trigger

`lsp.setup()` is wired to `User LazyDone` in `nvim/lua/plugin-loader.lua`. The
registration is unconditional, so it runs on every startup once lazy.nvim has finished
loading startup plugins and before Neovim reads file arguments. In particular, providers
can register their own file-read autocmds during setup and still catch the first file
opened; `manager.setup()` is idempotent.

`nvim/lua/core/autocmds.lua`'s `_file_opened` augroup still fires `User FileOpened` for
lazy-loaded plugins, but does not call `lsp.setup()`.

## The scope boundary

Only servers that pass **both** the built-in whitelist and the mason package check take part
at all: `builtin_servers[s]` must exist (from `lsp/config.lua`'s `servers`), and
`mason-lspconfig.get_mappings().lspconfig_to_package` must have a package for it. The mason
check is the scope boundary the config has always drawn — mason-lspconfig's own
`automatic_enable` iterates that same mapping and nothing else.

The mason boundary has to be explicit because there are 392 servers on the runtimepath and
only 178 have a package. Treat "no package" as "nothing to manage" and the other 112 get
attached to every buffer of any filetype they declare. Most of them die on a missing
executable, but a few do not — `gitlab_duo` runs `npx`, `turtle_ls` runs `node`,
`tvm_ffi_navigator` runs `python` — and those really do get spawned on every Java or HTML
buffer you open.

Both checks live in `nvim/lua/lsp/filetypes.lua` (`M.is_allowed` for the whitelist and
overrides, `M.in_scope` for the mason boundary, injected by the manager) rather than inside
`manager.setup()`, so that `effective()` and `servers_for()` tell the truth to every
consumer. Filtering only in the manager leaves `:NeovimInfo` listing servers that will
never run — and, since `is_installed()` returns false for them, listing them under
*Awaiting install*, which is a lie.

Out-of-scope servers are still recorded in `declared`, because that reading of what the
servers say stays faithful and `validate()` needs it to tell a typo apart from a rule that
bit.

## How to select and disable

The built-in whitelist is the actual list of servers allowed to run. Maintain it only in
`nvim/lua/lsp/config.lua`'s `servers` table.

- **Allow a server** → add its name to `servers` in `nvim/lua/lsp/config.lua`. It must be
  mason-shipped to take part.
- **Override a server's configuration** → `cfg.lsp.servers.<name> = { ... }` in
  `nvim/config.lua`. Missing entries mean no override. `enabled` and `filetypes` are
  control fields here and are stripped before the config reaches `vim.lsp.config`.
- **Disable a whitelisted server directly** →
  `cfg.lsp.servers.<name> = { enabled = false }` (or `false`) in `nvim/config.lua`. It
  neither runs nor gets installed for any filetype.
- **Drop a filetype globally** → add it to `skipped_filetypes` in `nvim/lua/lsp/config.lua`.
- **Per-filetype exclusion** → not supported; do not reintroduce it. Servers that declare
  many filetypes belong outside the whitelist or disabled via `cfg.lsp.servers`, because
  trimming them one filetype at a time means an entry in nearly every table and the next
  filetype brings the same server back.

Unknown keys in `cfg.lsp.servers` are reported by `validate()` and ignored.

`:NeovimInfo` on a buffer shows what survived: the running clients, then
`Enabled:` and `Awaiting install:` for that filetype.

## jdtls: the project-dependent parts

`nvim/lua/lsp/providers/jdtls.lua` is `require`d exactly once, at startup, via
`manager.resolve_config()`. Anything project-dependent captured at require time would
freeze to whatever buffer happened to be open then — so the provider is split in two:

- **Session-scoped** (the returned table): the JVM argv, SDKMAN runtimes, the lombok agent,
  the equinox launcher jar. None of it depends on the project, so resolving it once is
  correct.
- **Per client** (the `cmd` function and `before_init`): `-data <workspace dir>` and
  `maven.userSettings`. `vim.lsp.start()` resolves `root_dir` per buffer on a deep copy of
  the config and hands that same copy to `cmd`, so `client_config.root_dir` is *this*
  client's project even though the stored config is static. `config.get_workspace_dir()`
  hashes the root, so each project gets its own Eclipse workspace.

`root_dir` (not static `root_markers`) calls `config.find_project_root()`. It keeps the
marker priority — a repository marker such as `.git` or `mvnw` normally wins — but checks
the nearest `pom.xml` against the root reactor's `<modules>` chain. A nested Maven project
the outer pom does not declare is not imported by jdtls, so its files resolve no Java
elements (`java.getFullyQualifiedName` returns null); such an orphan module is opened with
its own `pom.xml` as the root instead.

`before_init` rather than `on_init`: Neovim sends `workspace/didChangeConfiguration` before
`on_init` runs, so a setting written there would never reach the server. It mutates
`client_config.settings.java.configuration.maven.userSettings` **in place** —
`client.settings` aliases that table, and reassigning the field wholesale would leave the
client pointing at the old one.

But `settings` alone is still too late for m2e's **first** import: it arrives in
`workspace/didChangeConfiguration` after `initialized`, while m2e starts importing during
`initialize`. `before_init` therefore also assigns the same table to
`client_config.init_options.settings`. Neovim builds `initialize`'s
`initializationOptions` from `config.init_options` *before* calling `before_init`, but it
keeps the table reference, so the field added there travels with the request. Without it
the first import resolves against the default `~/.m2/repository`, reports "Missing
artifact" for every private dependency, and only the later re-import — the one triggered
by the late settings — succeeds.

jdtls also sends `workspace/executeClientCommand` requests: `java.reloadBundles` at
startup, plus `editor.action.triggerParameterHints` and
`java.action.organizeImports.chooseImports` from features the config declares support for.
The provider registers a handler that answers with an empty list — there is no bundle
manager or import picker here. With no handler Neovim replies `MethodNotFound`, which
jdtls logs as an error on every start.

Note `_root_markers` is an `opts` field, not a config field — `vim.lsp.start` only resolves
a root when it is passed as `{ _root_markers = ... }`.

## Pitfalls this design has already hit

- **`automatic_installation` is a dead key** in mason-lspconfig 2.x; nothing ever read it,
  so nothing was ever installed ahead of time. `automatic_enable` defaults to **true**, and
  `ensure_installed` / `automatic_enable` are the keys that exist.
- **New mason packages drift in.** The queue is built from what servers declare, so before
  the built-in whitelist a package added upstream that declares a filetype you open got
  installed and enabled without anyone asking for it. That is how `codebook` arrived: a
  spell checker, the same category as the already-skipped `harper_ls` and `ltex`, which
  happens to declare `java`. The built-in whitelist is the structural answer: new packages
  now stay off until someone adds them to `servers` in `nvim/lua/lsp/config.lua`.
- **A package installed on disk is not the same as enabled.** Removing a server from the
  whitelist or disabling it via `cfg.lsp.servers` stops it running but leaves the package
  installed; use `:MasonUninstall <package>` to remove it.
- **Per-filetype exclusion does not scale** to servers that declare 20+ filetypes, which is
  why the mechanism was removed rather than kept.
- **`vim.fs.root` special-cases bufnrs**: for a buffer whose `buftype` is not `''` it
  resolves against `uv.cwd()` instead of the buffer name. `nvim_create_buf(false, true)`
  gives `buftype=nofile`, so probes written that way silently measure the cwd.

## Verifying a change

`lsp.setup()` runs on `User LazyDone` during startup, so it has already completed by the
time a deferred probe runs. Passing a real file still exercises filetype attachment:

```bash
nvim --headless -u "$HOME/.config/dotfiles/nvim/init.lua" lua/plugins.lua \
     -c "luafile /tmp/probe.lua"
```

```lua
-- /tmp/probe.lua
local function out(s) io.stdout:write(s .. "|END\n") end
vim.defer_fn(function()
  local ft = require "lsp.filetypes"
  for _, t in ipairs { "java", "html", "lua", "python" } do
    out(("ATTACH[%s]=%s"):format(t, table.concat(ft.servers_for(t), " ")))
  end
  local on, off = {}, {}
  for _, n in ipairs(ft.servers()) do
    if #ft.effective(n) > 0 then
      table.insert(require("lsp.manager").is_installed(n) and on or off, n)
    end
  end
  out("ENABLED=" .. #on .. " AWAITING_INSTALL=" .. #off)
  out "DONE"
  vim.cmd "qa!"
end, 8000)
```

`ATTACH[java]` should be exactly `jdtls`; anything else in there is a server that will be
spawned the next time you open a Java file.
