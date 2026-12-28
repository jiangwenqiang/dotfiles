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
| `nvim/lua/lsp/init.lua` | Entry point. `common_capabilities` / `common_on_attach` / `common_on_init` / `common_on_exit`, and `setup()` which installs the inline RPC response shim and calls the manager. |
| `nvim/lua/lsp/providers/*.lua` | Per-server overrides, merged over the defaults by `manager.resolve_config()`. `jdtls`, `jsonls`, `kotlin_language_server`, `lua_ls`, `tailwindcss`, `vuels`, `yamlls`. |
| `nvim/lua/lsp/jdtls/*` | jdtls-only helpers: `config.lua` (paths, markers, root resolution, workspace dir), `install.lua` (downloads the configured milestone archive when missing), `lombok.lua`, `decompile.lua`, `cursor.lua` (Java type cursor on initial open), `copy.lua` (Java copy helpers; registers `<leader>ly` buffer-locally on `FileType java` to copy the fully qualified name under the cursor, so it reports "not attached" while jdtls is still starting). The jdtls provider's `on_publish_diagnostics` drops push diagnostics for buffers that are not loaded. |
| `nvim/lua/lsp/utils.lua` | Shared LSP helpers: on-attach setup for document highlight, document symbols, CodeLens refresh and inlay hints (including the buffer-local `<leader>lh` toggle), `format`/`format_filter`, location-to-quickfix conversion, and single-result jump. `common_on_attach` installs the toggle for servers advertising `textDocument/inlayHint`; the jdtls provider calls `enable_inlay_hints`/`setup_inlay_hints` because JDT LS registers that capability dynamically after initialize. |
| `nvim/lua/lsp/symbols.lua` | Async Telescope pickers for LSP symbols, sharing the internal symbol row layout. `document()` queries `textDocument/documentSymbol` for the current buffer; it pre-requests before opening Telescope: 0 results notify, 1 result jumps directly, multiple results open Telescope preloaded, and progress reports as `document symbols`. `workspace()` is a debounced interactive picker for `workspace/symbol` built on `lsp.picker`; it skips empty queries, falls back to another buffer's client, stays open even for a single result so the user selects it with `<CR>`, and reports progress as `workspace symbols` or `workspace symbols "<query>"`. |
| `nvim/lua/lsp/locations.lua` | Async Telescope pickers for `textDocument/references`, `textDocument/definition`, `textDocument/declaration`, `textDocument/typeDefinition` and `textDocument/implementation`, backed by `cache.lua`. All pre-request before opening Telescope: 0 results notify, 1 result jumps directly without opening a list, and multiple results open Telescope preloaded. Progress labels are `references`, `definitions`, `declarations`, `type definitions` or `implementations`, followed by ` for <cword>` when the cursor is on a word. |
| `nvim/lua/lsp/cache.lua` | Shared LSP request cache: keys by method, buffer changedtick, caller discriminator (cursor identifier for position requests) and supporting clients, shares in-flight requests between pickers and idle prefetch, and drops entries on edits, saves, buffer wipeout and after 30s. Wired for locations, document symbols and workspace symbols; jdtls starts idle prefetch for references on `CursorHold` once the cursor rests on an identifier. |
| `nvim/lua/lsp/picker.lua` | Shared async Telescope picker plumbing for LSP requests: loads results asynchronously (once and cached, or debounced per prompt), filters cached entries on later prompt edits, and provides `present_preloaded(items, errors, opts, spec)` for one-shot pickers (notify errors, optional filter, jump on one, notify on none, or open preloaded). It does not change the Telescope title for loading; all LSP searches report progress through `lsp.search` using each picker's `search_label`. |
| `nvim/lua/lsp/search.lua` | Shared `LSP: searching <label>...` command-line indicator for all LSP searches. It shows after a 200ms delay, coalesces concurrent tokens, displays the latest active search, restores the previous label when the latest finishes, truncates long labels to the command-line width, and clears the message when the last token finishes. |
| `nvim/lua/lsp/code-action.lua` | `<leader>la` code-action flow: sends one `textDocument/codeAction` request with `only = { 'quickfix', 'source' }`, prefers quickfix actions when any client returns them and otherwise falls back to source actions (for `tsc`/TS7, which only implements `source.*`), then selects via `vim.ui.select` and applies edits/commands (resolving first when needed). `default()` implements `gra` by wrapping official `vim.lsp.buf.code_action()` with a `filter` that drops duplicate titles from the same client (jdtls returns `Organize imports` twice, as `quickassist` and `source.organizeImports`) and command-only actions whose command neither the client nor the server supports (jdtls client-extension commands such as `java.action.applyRefactoringCommand`). |
| `nvim/lua/lsp/null-ls.lua` | null-ls setup, source registration and provider listings under `formatters`, `linters` and `code_actions`. A separate system from the above. |
| `nvim/lua/ui/info.lua` | The `:NeovimInfo` popup, including the automatic-LSP section. |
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

### Pinned installs outside Mason

`manager.lua`'s `pinned_installs` maps a server to a `version()` resolver plus its own
`is_installed` and `install` functions. Entries are still gated by the whitelist and the
Mason mapping (`is_managed` / `package_name`), so the scope boundary is unchanged. When the
resolver returns nil, the server takes the normal Mason path; when it returns a version,
the pin replaces only the installed check and install. Currently only `jdtls` is wired:
its version comes from `cfg.lsp.jdtls.version` (defaults to an empty `jdtls = {}` table in
`lsp/config.lua`; `nvim/config.lua` sets `"1.63.0"`). Unset means Mason manages jdtls
exactly as before. Set means `lsp.jdtls.config.get_root()` resolves to
`~/.local/opt/jdtls/<version>` (the 1.63.0 copy shared with Zed), the manager checks that
root for a launcher jar and platform config directory with `config.is_installed()`, and a
missing install runs `lsp.jdtls.install()` instead of Mason's 1.64.0 package — Mason's
snapshot URL for 1.64.0 returns 404, and 1.64.0 registers `JavaSE/compact*`, which m2e maps
all Java 8 projects to (m2e-core#2273).

The pinned installer reads `milestones/<version>/latest.txt` for the build filename,
downloads that tarball with `curl`, extracts it with `tar` into a sibling staging
directory, validates the staged root with `config.is_installed(staging)`, makes
`bin/jdtls` executable and renames staging into place. It notifies `Installing [jdtls]...`
/ `Installation complete for [jdtls]` like the Mason path and activates the server on
success; on failure it reports the reason and does not touch Mason. An existing but
incomplete root is reported instead of being overwritten. `filetypes.validate()` warns
and the pin is ignored if `cfg.lsp.jdtls.version` is not a milestone string like
`"1.63.0"`.

### Startup trigger

`lsp.setup()` is wired to `User LazyDone` in `nvim/lua/plugin-loader.lua`. The
registration is unconditional, so it runs on every startup once lazy.nvim has finished
loading startup plugins and before Neovim reads file arguments. In particular, providers
can register their own file-read autocmds during setup and still catch the first file
opened; `manager.setup()` is idempotent.

`nvim/lua/core/autocmds.lua`'s `_file_opened` augroup still fires `User FileOpened` for
lazy-loaded plugins, but does not call `lsp.setup()`.

On a fresh setup the Mason registry is downloaded asynchronously, so the package mapping can
still be empty at `User LazyDone`. `manager.setup()` treats an empty
`mason-lspconfig.get_mappings().lspconfig_to_package` as "registry not loaded yet", not as
"every server has no package": it defers without validating or setting `did_setup`, joins
`mason-registry.refresh()`, and retries when `update:success` fires. Once the mapping is
available it validates and builds normally, and checks already-loaded buffers so a file
opened while waiting still triggers its pending installs. A failed refresh reports that the
Mason registry is unavailable once and keeps waiting for a later successful update; it never
emits false per-server "mason has no package" warnings.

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
- **Pin jdtls to an Eclipse milestone** → `cfg.lsp.jdtls.version = "1.63.0"` in
  `nvim/config.lua`; it installs under `~/.local/opt/jdtls/<version>`. Leave it unset to
  let Mason manage jdtls.
- **Choose the Lombok version** → `cfg.lsp.jdtls.lombok_version` in `nvim/config.lua`:
  `"latest"` (default) reads Maven Central's `maven-metadata.xml` `<release>`, caching the
  result in `<jdtls root>/lombok/.latest-version` for 24h; a version such as `"1.18.48"`
  or `"nightly"` is used directly. The jar is cached as `<root>/lombok/lombok-<version>.jar`.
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
  correct. Paths resolve against `config.get_root()`: the pinned milestone root when
  `cfg.lsp.jdtls.version` is set, otherwise Mason's package directory.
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

`extendedClientCapabilities` deliberately leaves the client-extension prompt and advanced
features off (`advancedExtractRefactoringSupport`, `advancedGenerateAccessorsSupport`,
`*PromptSupport`, `extractInterfaceSupport`, `inferSelectionSupport`,
`moveRefactoringSupport`). Those make jdtls return commands such as
`java.action.overrideMethodsPrompt`, `java.action.generateAccessorsPrompt` and
`java.action.applyRefactoringCommand`, which only vscode-java implements; selecting one in
Neovim warns `does not support command ... may require a client extension`. With them off
jdtls returns ordinary edit-producing actions for getters/setters and extract refactors,
and omits prompt-only actions. The one command jdtls still emits unconditionally
(`Change signature for ...`, as `java.action.applyRefactoringCommand`) is dropped by
`lsp/code-action.lua`'s unsupported-command filter.

After a project import, jdtls also pushes `textDocument/publishDiagnostics` for every
workspace file with problems — thousands of notifications in this repo. Neovim's default
handler calls `vim.fn.bufadd()` for each URI and `vim.diagnostic.set()` on the main loop,
so an unopened file becomes an unloaded buffer and the burst blocks scheduled callbacks
long enough to stall unrelated UI (an open Telescope picker waiting on its scheduled
completion stays empty with no results, even when its LSP results are a cache hit).
The jdtls provider's `on_publish_diagnostics` handler drops notifications whose buffer
is not loaded; jdtls republishes on `textDocument/didOpen`, so opened files still get
diagnostics. This also keeps the session from accumulating a buffer for every Java file in
the workspace.

`search.scope = "all"` lets JDT LS searches include dependency and JDK class files, so
workspace symbols can find classes inside jars. The trade-off is that a references search on
a JDK type such as `Map` can return thousands of `jdt://` locations after ~12s;
`references.includeDecompiledSources` is false so JDT LS does not try to download sources for
decompiled classes (attached JDK sources can still match).

The provider sets `settings.java.import.gradle.annotationProcessing.enabled = false`.
JDT LS 1.63.0 ships Buildship 3.1.13, whose annotation-processor sync resolves the
`annotationProcessor` configuration from a Gradle tooling-model builder; Gradle 9 rejects
that without an exclusive lock, failing the whole import. Disabling annotation-processor
syncing only skips syncing AP configuration into the workspace.

`jdt://` decompiled buffers are loaded by `jdtls/decompile.lua`'s single `BufReadCmd`
handler, registered once by the provider before any jump rather than from each client's
`on_attach`. The handler picks the originating Java buffer's jdtls client (passed through
`utils.jump_to_item`) or the client cached for that URI, so a reload after `:bd` reaches
the same workspace. The buffer is marked `buftype=nofile` before the decompiled content is
inserted and is attached explicitly to that one client; `nofile` also keeps
`vim.lsp.enable`'s FileType callback from starting a second jdtls for the virtual buffer.
The provider's `root_dir` declines `jdt://` buffers without calling `on_dir` —
`vim.fs.root` treats non-file URLs as `uv.cwd()`, which previously started another jdtls
on the repository root.

Those results were also expensive on the Neovim side:
`vim.lsp.util.locations_to_items()` calls `bufload()` for every non-file URI, which runs
`lsp/jdtls/decompile.lua`'s synchronous `BufReadCmd` per class and blocks the editor until all
of them are decompiled. `lsp/utils.lua` converts non-file URIs to placeholder quickfix items
without loading them, so a class is decompiled only when selected.

Note `_root_markers` is an `opts` field, not a config field — `vim.lsp.start` only resolves
a root when it is passed as `{ _root_markers = ... }`.

## kotlin_language_server: Gradle build scripts

Kotlin Language Server 1.3.13 runs on Java 11+, but the Mason launcher honors
`$JAVA_HOME`, which from a shell inherits SDKMAN's `current` runtime (Java 8 on this
machine, needed for Java 8 projects). Its bundled Kotlin compiler also rejects Java 25's
version string (`JavaVersion.parse` throws `IllegalArgumentException: 25.0.5.1`). The
provider therefore picks the highest installed SDKMAN runtime in 11..21 and passes it as
`cmd_env.JAVA_HOME`.

Both `settings.kotlin.scripts.enabled` and `buildScriptsEnabled` default to false, so
`build.gradle.kts` gets no analysis without them. KLS builds its compiler while handling
`initialize` — before Neovim's `workspace/didChangeConfiguration` arrives — so it first
compiles Gradle scripts without script templates and reports every Gradle symbol as
unresolved. Updating the configuration later flips `ScriptsConfiguration` but does not
re-instantiate the compiler; `on_init` therefore schedules a `workspace/didChangeWorkspaceFolders`
remove/re-add of the project root, which changes the classpaths and makes KLS rebuild the
compiler with the script settings applied.

nvim-lspconfig's default sets `init_options.storagePath` to the project root, leaving an
untracked `kls_database.db` there. The provider's `before_init` overrides it to
`stdpath("cache")/kotlin-language-server/<sha256(root)>`.

## nvim-mybatis attach guard

`nvim-mybatis` starts its LSP on every Java `FileType` whenever the buffer's module root
is found, without checking whether the project uses MyBatis. The guard lives in the
plugin itself (`jiangwenqiang/nvim-mybatis`, `lua/nvim-mybatis/detect.lua`, pinned by
`nvim/snapshots/default.json`): `should_attach_java` is called from its Java `FileType`
autocmd. It rejects Java buffers with a non-empty `buftype`, URI names, or no module root,
and otherwise requires one of these:

- the current buffer mentions `mybatis` / `ibatis`;
- a build file (`pom.xml`, `build.gradle`, `build.gradle.kts`,
  `gradle/libs.versions.toml`) between the module root and project root mentions MyBatis
  (case-insensitive);
- a Java or XML file under the module root mentions MyBatis / iBATIS, or an XML file has a
  `<mapper>` / `<sqlMap>` root with `namespace`.

The module scan covers transitive dependencies: when the build file has no literal
`mybatis` but code imports `org.apache.ibatis` / `org.mybatis` (or a mapper XML exists),
the server still starts; a transitive jar that is present but unused keeps it off. The
scan skips build output directories and is cached per module (negative results expire after
10 seconds). Non-Java buffers keep the original path. MyBatis projects still see `mybatis`
alongside `jdtls`; non-MyBatis Java buffers see only `jdtls`. Mapper XML attachment is
already gated by the plugin's own mapper-root check and stays untouched.

## Keymaps

LSP keymaps follow Neovim's built-in defaults (`:help lsp-defaults`). A custom
implementation for an action with an official key overrides that exact key
buffer-locally on `LspAttach`; it never introduces a second key or binds a bare
prefix like `gr`. The `<leader>l` namespace is kept only for actions with no
official default, plus the quickfix-preferred code-action variant.

| Action | Key | Implementation | Scope |
| --- | --- | --- | --- |
| Rename | `grn` | official `vim.lsp.buf.rename()` | global official |
| Code action (all) | `gra` | custom `lsp.code-action.default()` wrapping official `vim.lsp.buf.code_action()` with per-client title dedupe and unsupported client-command filtering | buffer-local on LSP attach (n, x) |
| Code action (quickfix preferred, source fallback) | `<leader>la` | custom `lsp.code-action.quickfix()` (one request with `only = { 'quickfix', 'source' }`; prefer quickfix actions when present, otherwise source) | global leader |
| References | `grr` | custom `lsp.locations.references({ include_current_line = true })` | buffer-local on LSP attach |
| Implementation | `gri` | custom `lsp.locations.implementations()` | buffer-local on LSP attach |
| Type definition | `grt` | custom `lsp.locations.type_definitions()` | buffer-local on LSP attach |
| Run code lens | `grx` | official `vim.lsp.codelens.run()` | global official |
| Document symbols | `gO` | custom `lsp.symbols.document()` | buffer-local on LSP attach |
| Definition | `gd` | custom `lsp.locations.definitions()` | buffer-local on LSP attach |
| Declaration | `gD` | custom `lsp.locations.declarations()` | buffer-local on LSP attach |
| Hover | `K` | custom `vim.lsp.buf.hover({ border = 'rounded' })` | buffer-local on LSP attach |
| Signature help (normal) | `gs` | custom `vim.lsp.buf.signature_help({ border = 'rounded' })` | buffer-local on LSP attach |
| Signature help (insert/select) | `<C-S>` | official `vim.lsp.buf.signature_help()` | global official |
| Line diagnostics float | `gL` | custom `vim.diagnostic.open_float` (`scope = 'line'`, focus behavior unchanged) | buffer-local on LSP attach |
| Next/prev diagnostic | `]d` / `[d` | custom `vim.diagnostic.jump` + float on jump | global override |
| First/last diagnostic | `[D` / `]D` | official | global official |
| Diagnostic under cursor | `<C-W>d` | official | global official |
| Format | `<leader>lf` | custom `lsp.utils.format()` | global leader |
| Inlay hints toggle | `<leader>lh` | `lsp.utils.setup_inlay_hints()` buffer-local toggle | buffer-local on LSP attach |
| Buffer/workspace diagnostics | `<leader>ld` / `<leader>lw` | Telescope | global leader |
| Diagnostics to loclist | `<leader>lq` | `vim.diagnostic.setloclist()` | global leader |
| Quickfix list | `<leader>le` | Telescope quickfix | global leader |
| Workspace symbols | `<leader>lS` | custom `lsp.symbols.workspace()` picker | global leader |
| LSP health / Mason | `<leader>li` / `<leader>lI` | `checkhealth vim.lsp` / `:Mason` | global leader |
| Copy Java reference | `<leader>ly` | jdtls copy adapter | buffer-local on `FileType java` |

Buffer-local mappings are installed in `common_on_attach` and are not removed on
`LspDetach`; they persist for the buffer's lifetime after the first attach.
Native `gr{char}` virtual replace remains inhibited by the official `gr*`
defaults, as in stock Neovim 0.13.

## Pitfalls this design has already hit

- **`automatic_installation` is a dead key** in mason-lspconfig 2.x; nothing ever read it,
  so nothing was ever installed ahead of time. `automatic_enable` defaults to **true**, and
  `ensure_installed` / `automatic_enable` are the keys that exist.
- **Fresh setup validated against an empty Mason registry.** Before the registry download
  completed, every whitelisted server was reported as "mason has no package for this
  server" and `effective()` was empty for the whole session. `manager.setup()` now defers
  until the Mason mapping is non-empty and retries after registry updates; an actually
  missing package is still reported by `validate()` once the registry is loaded.
- **New mason packages drift in.** The queue is built from what servers declare, so before
  the built-in whitelist a package added upstream that declares a filetype you open got
  installed and enabled without anyone asking for it. That is how `codebook` arrived: a
  spell checker, the same category as the already-skipped `harper_ls` and `ltex`, which
  happens to declare `java`. The built-in whitelist is the structural answer: new packages
  now stay off until someone adds them to `servers` in `nvim/lua/lsp/config.lua`.
- **A package installed on disk is not the same as enabled.** Removing a server from the
  whitelist or disabling it via `cfg.lsp.servers` stops it running but leaves the package
  installed; use `:MasonUninstall <package>` to remove it.
- **JDT LS omits `result` when its handler returns null.** `textDocument/typeDefinition`
  on a method name (for example `grt` on a method declaration or call) resolves an
  `IMethodBinding`, which JDT LS's handler does not handle, so it returns Java `null` and
  its serializer drops the field: the wire message is just `{"jsonrpc":"2.0","id":N}`.
  Neovim 0.13 rejects that as `INVALID_SERVER_MESSAGE` before the request callback runs.
  `lsp/init.lua`'s inline RPC response shim wraps `vim.lsp.rpc.start` and normalizes
  responses missing both `result` and `error` to `result: null`, so such positions simply
  yield no result. The shim is installed in `lsp.setup()` before any client starts and
  applies to all servers.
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
