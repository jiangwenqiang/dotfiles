# Java controller request-path search

Date: 2026-12-28
Status: proposed

## Intent

Let the Java projects opened in this Neovim config jump from a Spring controller
request path to the matching Java controller method. The user types (or
fuzzy-searches) a URL path such as `/returnWarehouse/page` in a Telescope picker
and presses Enter to land on the controller method.

Option A was chosen: a custom picker in this repository rather than adopting a
third-party plugin wholesale. The implementation must take proven ideas from
open-source plugins while keeping CPU, memory, and idle work low for the
`dmall-os.cn` monorepo.

## Goals

- Search controller mappings by URL path, HTTP method, controller class, or
  method name, and jump to the method declaration (line and column).
- Resolve the full route: class-level `@RequestMapping` prefix + method-level
  mapping, including multiple paths and multiple HTTP methods.
- Stay out of the way: zero work at startup, zero background timers when idle.
- Keep the picker responsive in a large multi-project workspace: for a single
  service root with a warm cache (no changed controller files), the validation
  pass and picker open should finish within ~100 ms and never parse unchanged
  files; a cold scan should finish in about 2 seconds without blocking the
  editor for long stretches.
- Cache extracted route metadata across Neovim restarts and reparse only files
  whose size/mtime changed.

## Non-goals

- No reverse lookup from a URL string under the cursor in an arbitrary file
  (can be added later if wanted).
- No runtime Actuator `/actuator/mappings` fetch; this repository is mostly
  traditional Spring MVC and the service is not assumed to be running.
- No full Spring annotation semantics (composed meta-annotations, interceptor
  prefixes, servlet context path, `@AliasFor`). Unresolved expressions are
  handled conservatively as described below.
- No new language server or dependency on Spring Boot Tools/VS Code extension
  jars.
- No change to the existing Java reference resolver or jdtls provider.

## Open-source references and what we take from them

- `DevDad-Main/spring-tools.nvim`: tree-sitter-based endpoint extraction under a
  project root, endpoint picker jumping to definitions, and an on-disk endpoint
  cache validated by file mtimes. We reuse the cache/mtime idea and picker UX,
  but not its full `find`-everything scan or its dashboard/process features.
- `beyondlex/telescope-spring.nvim` (fork of the removed
  `zerochae/telescope-spring.nvim`): single `rg` scan plus Telescope table and
  class-prefix concatenation. We keep the `rg` prefilter idea, but use the
  repository's Java lexer/parser for annotation arguments instead of fragile
  per-annotation regexes and repeated `rg` calls.
- This repo's `nvim/lua/core/java/sources.lua`: project root resolution, async
  `vim.system`/`vim.schedule` batching, stale/mtime cache validation, and
  injectable `M.runtime` for tests. The new module follows these patterns and
  reuses the existing root walk-up logic (exposed as
  `sources.get_root_for_path`) so route search scopes to the current buffer's
  single project root.

## Design

### Files

New modules:

- `nvim/lua/core/java/endpoint.lua` — extraction, async index/cache and
  Telescope picker (Telescope is still required lazily when presenting):
  - `M.parse_source(source)` → list of route entries (pure, unit-testable).
  - `M.get_roots(opts)` — resolves the current buffer's single project root
    via `sources.get_root_for_path` (unnamed buffers fall back to
    `sources.get_roots`).
  - `M.find_async(opts, cb)` — scan controller files, parse changed files,
    merge with memory/disk cache, call `cb(entries, err)`.
  - `M.invalidate(path_or_root)`, `M.reset()`, `M.runtime` for tests.
  - `M.entry_maker(route)`, `M.open(opts)` — Telescope picker, display/ordinal,
    preview (`path`/`lnum`/`col`), optional initial query, select/jump, and
    loading/error handling.

Modified files:

- `nvim/lua/core/java/parser.lua` — additive change: collect annotations while
  skipping modifiers (`skip_mods` stays behavior-compatible) and expose them on
  type nodes and method nodes as `{ name, start_tok, end_tok, args_from,
  args_to }`. Route extraction reads annotations from these nodes instead of
  rescanning declarations.
- `nvim/lua/core/java/sources.lua` — additive helper
  `M.get_root_for_path(path, opts)` exposing the existing highest-marker
  walk-up logic used by `get_roots`, so route search can resolve one project
  root for the current buffer without changing `get_roots` semantics.
- `nvim/lua/core/java/init.lua` — export `open_endpoints` / `find_endpoints_async`.
- `nvim/lua/core/commands.lua` — add `:Endpoints [query]`.
- `nvim/lua/core/which-key.lua` — add `<leader>se` = `:Endpoints` ("REST
  Endpoints").

Only the new modules and the additive parser/sources helpers carry logic.

### Extraction rules (`M.parse_source`)

Input source is tokenized with the existing `core.java.lexer`; parser produces
types, methods, and annotation token ranges. Literal argument values are sliced
from the source using token row/col positions (the lexer intentionally keeps
string literals opaque).

- A controller is a type annotated `RestController` or `Controller` (match the
  simple or qualified annotation's last segment). Non-controller types are
  ignored. A bare mapping with no path attribute uses `""` as its method path.
- Class prefix: class-level `@RequestMapping` path attribute(s). If absent,
  prefix is `""`.
- Method mappings: `@GetMapping`/`@PostMapping`/`@PutMapping`/`@DeleteMapping`/
  `@PatchMapping` and `@RequestMapping`. Non-mapping methods are ignored.
- Attribute evaluation for path (`positional`, `value =`, or `path =`):
  - string literal; `+` concatenation of string literals and resolvable
    same-file constants;
  - brace array `{ ... }` of the above → one route per resolved path; each
    array element is evaluated independently;
  - escapes: decode `\\`, `\"`, `\'`; other escapes kept literally (URLs do not
    normally use them).
- Same-file constant resolution:
  - Only fields declared in the same file with `static final String` modifiers
    and an initializer are eligible. The initializer must itself be a string
    literal or a `+` concatenation of literals/resolvable constants (resolved
    recursively with a cycle guard). Other initializers (method calls,
    ternaries, references to fields in other files/classes, etc.) are
    unresolved.
  - Simple names (`PATH`) resolve in the lexically enclosing type chain of the
    annotated declaration (innermost declaring type first, then outer types).
    Fields from other sibling/nested types are not found by a simple name.
  - Qualified names (`Constants.PATH`, `Outer.Inner.PATH`) resolve the type
    prefix against type declarations in the same file. The match must be
    unique: an unknown type, unknown field, or more than one matching type
    declaration is unresolved. Lookup is in that type only; inheritance is not
    followed.
  - Expressions are all-or-nothing per array element: `BASE + "/path"` is
    supported, but if any term is unresolved the whole path element is skipped
    and a debug reason is recorded. Resolvable siblings in the same brace array
    still produce routes. This never crashes the index.
- HTTP method composition follows Spring's intersection/union merge rule:
  - Fixed mapping annotations (`@GetMapping`, etc.) declare their own method;
    `@RequestMapping(method = RequestMethod.GET)` or arrays
    `method = {RequestMethod.POST, RequestMethod.GET}` declare the listed
    methods.
  - The resulting methods for a controller method are the **union** of the
    explicit methods declared on the class-level `@RequestMapping` and those
    declared on the method-level mapping. E.g. class-level `method = POST` plus
    method-level `@GetMapping` yields both `GET` and `POST` routes. Explicit
    method-level methods do not override class-level methods.
  - `ANY` is emitted only when neither level declares any HTTP method.
  - Emit one route entry per (resolved path, resolved HTTP method), or one
    `ANY` entry per resolved path when the union is empty. Collapse duplicate
    (method, path, method-decl) entries.
- Full path: Spring-style concatenation of class prefix + method path (Spring
  concatenates even if the method path starts with `/`), normalized to a
  leading `/`, duplicate slashes collapsed, trailing slash removed except root
  `/`.
- Each route entry represents exactly one HTTP method (or `ANY`) and has:
  `{ method, path, class_name, method_name, filename, lnum, col_cp,
     col_byte, display, ordinal }`
  - `lnum` is the 1-based method-name line.
  - `col_byte` is the 0-based UTF-8 byte offset of the method-name token on
    that line (the lexer's token column convention).
  - `col_cp` is the corresponding 1-based UTF-8 codepoint column, computed
    from `col_byte` via `core.java.coordinates.byte_to_cp_col`, and is what
    `core.java.actions.jump` consumes.
  - Telescope's preview entry uses `col = col_byte + 1` (Telescope expects a
    1-based byte column), so multi-byte characters before the method name do
    not shift preview highlighting.
- Row display: `METHOD  /full/path  Class#method  relative_path`
  (path first after method so narrow terminals keep the useful part).
  Ordinal contains the single method, full path, class, method name, and
  relative file path, which makes Telescope fuzzy search on any of them work.
  Multiple methods therefore appear as separate rows (`GET ...`, `POST ...`).

### Scope and controller discovery

- Scope is the current buffer's project root, not the union of every active
  Java root. `endpoint.M.get_roots(opts)` resolves:
  - `opts.root` if explicitly passed (test/debug override);
  - otherwise, when the current buffer has a file path, that path's single
    highest-marker project root via the new `sources.get_root_for_path`.
    Other active jdtls client roots and a wider editor cwd do **not** widen or
    replace it. In this workspace a file in
    `order-appointment/order-appointment-partner-api/...` resolves to
    `order-appointment` (its enclosing `.git` and `pom.xml`), so all modules of
    that service are searched while the rest of `dmall-os.cn` is not. If a
    project has its `.git`/build marker only at a higher monorepo root, the
    same walk-up climbs to that root;
  - only when the current buffer is unnamed does it fall back to
    `sources.get_roots()` (existing union behavior for buffers with no
    project identity).
- Discovery runs one async command per root:
  `rg --files-with-matches --hidden --glob '*.java' --glob '!.git' -e '@([A-Za-z_][A-Za-z0-9_]*\.)*(RestController|Controller)\b'`
  which covers both simple and fully qualified annotations
  (`@org.springframework.web.bind.annotation.RestController`) while excluding
  names like `@RestControllerAdvice` (word boundary after `Controller`).
  A missing/failed `rg` produces a clear error rather than scanning the whole
  tree in Lua. Measured on `dmall-os.cn`: 713 controller files in ~0.9 s for
  the whole repo; a single service root is much smaller.
- Files without any `Mapping` substring are still recorded in the cache with
  an empty route list and their current `stat_sig`, without lexing, so a file
  whose mappings were removed loses stale routes instead of being skipped
  while keeping old cached ones.

### Cache and resource budget

- In-memory: one index per root, with per-file entries keyed by absolute path:
  `{ stat_sig = "<mtime_ns>:<size>", endpoints = {...} }`.
- On disk: `stdpath("cache") .. "/java/endpoints/<sha256(root)>.json"`, format
  versioned; atomic write (temp file + rename) and only written when the index
  changed. Stores only per-file stat signatures and extracted route entries
  (no source text or AST), keeping it small. A missing, unreadable, malformed,
  or wrong-version cache file is treated as empty (no error surfaced; rebuilt
  and atomically replaced on the next successful scan). After `:Endpoints`
  cold start or `M.reset()`, a new process/session or cleared memory index
  loads the disk cache before validation so unchanged files are not re-parsed.
- `find_async` flow:
  1. Load memory cache (or disk cache on first use).
  2. Run the `rg` controller listing asynchronously.
  3. For each listed file, `uv.fs_stat`; unchanged files reuse cached routes
     (including a cached empty list).
  4. For changed/new files, read the file. If it contains no `Mapping`
     substring before lexing, store `endpoints = {}` with the new `stat_sig` (not
     the old cached routes); this guarantees that removing the last mapping
     annotation from a still-`@Controller` file makes its old routes disappear.
     Otherwise parse. Parse changed/new files in bounded batches yielding to
     the event loop via `vim.schedule` (e.g. time budget ~8 ms per tick), so
     opening/typing is never blocked for long. Files no longer returned by the
     listing are dropped from the index.
  5. Merge, sort deterministically by path then method then class/method, save
     disk cache if dirty (including entries whose `stat_sig` changed to an
     empty route list), invoke callback.
- No startup hooks, no persistent/idle timers, no autocmds: work happens only
  when the picker is opened. Progress notification is owned by the shared
  per-root scan, not by each picker request: an in-flight scan may have at most
  one one-shot timer (~150 ms), which emits a single `notify` for that scan and
  is always stopped and closed when the scan completes, errors, is cancelled,
  or is reset/invalidated. It also sets a `notified` guard so it cannot fire
  twice. Repeated picker opens that join the same in-flight scan create no
  additional timer and no additional notification; superseded picker callbacks
  are ignored, and because they never own a timer they cannot produce a late
  or duplicate indexing notification. `BufWritePost` invalidation is
  unnecessary because the next open compares mtimes; no idle CPU/disk
  activity.
- Cancellation/coalescing: concurrent `find_async` calls for the same root join
  the in-flight scan (one `rg` listing/parse pass, all waiters receive the same
  validated result); a new scan after edits starts fresh only for changed
  files.
- Warm latency target and verification: with a warm memory/disk cache and no
  changed controller files, `find_async` for one service root only runs `rg`
  listing + `uv.fs_stat` validation and invokes `cb` within ~100 ms on a local
  SSD (no lexing/parsing). Cold first indexing of one service root targets
  ~2 s. The manual verification records both timings; the single shared-scan
  timer (cleaned up on completion/error/cancel/reset) fires after ~150 ms to
  report indexing progress once if validation/parsing is still running.

### Picker UX

- `:Endpoints [initial query]` and `<leader>se` open a Telescope (dropdown
  theme consistent with the config) picker.
- Each open validates asynchronously and then opens the picker with fresh
  results; unless validation/parsing exceeds ~150 ms (then notify
  `"Endpoints: indexing ..."` once), it opens without a notification, with
  the warm target of ~100 ms. Errors show a single notify and do not leave a
  broken picker.
- Selecting a row closes Telescope and reuses `core.java.actions.jump`
  (applying the existing lir/insert-mode column guard) to open the file and
  place the cursor on the method name. Preview shows the source file around the
  method using the entry's byte column (`col = col_byte + 1`).
- Repeated opens: `endpoint` keeps at most one picker and a monotonically
  increasing request sequence. If `open()` is called while an earlier request
  is still indexing, it joins the same shared scan and does not create its own
  timer or notification; only the latest request opens the picker when the
  scan completes, and earlier callbacks are ignored. The scan keeps its single
  timer/notice until completion/error/cancel/reset. If a route picker is
  already open, opening again closes the previous picker before showing the
  new one.
- Optionally map `<CR>` only; filtering uses Telescope's generic sorter.

## Edge behavior and calls made

- **Mappings on interfaces/superclasses are out of scope in v1.** A controller
  must carry `@RestController`/`@Controller` and the path annotations itself.
  A survey of `dmall-os.cn` found no controllers whose mappings live on an API
  interface (713 controller files, 2 implement a non-controller interface), so
  this limitation does not hide any route today. Supporting inherited mappings
  later would mean indexing non-controller interfaces and resolving type
  hierarchies.
- **Picker waits for a validated index rather than showing partial/stale rows.**
  Each open runs the controller listing and mtime/size checks; warm opens avoid
  all parsing and target ~100 ms for one service root. If validation/parsing
  takes longer than roughly 150 ms, one info notification says indexing is in
  progress; the picker opens once the fresh index is ready. This keeps the
  Telescope finder a simple static table and guarantees results are never
  stale. The scope stays the current buffer's single service root even when
  multiple jdtls roots are active or cwd is a monorepo parent directory.
- **HTTP method composition:** the class-level `@RequestMapping` contributes
  its path always. Its declared `method`s and the method-level mapping's
  declared methods combine as a **union**, matching Spring's
  `RequestMethodsRequestCondition.combine`. For example, class-level
  `method = POST` plus method-level `@GetMapping` produces both `POST` and
  `GET` route rows, and class-level `{POST, GET}` plus method-level
  `@RequestMapping` with no `method` produces both. Only when neither level
  declares a method is the result `ANY`; it is displayed as `ANY` and its
  search ordinal also includes the usual HTTP method names so a query like
  `GET /run` still finds it. One entry/row per resulting method.
- **Mixed resolvable/unresolvable path arrays:** each array element is resolved
  independently. Resolvable elements still produce routes; only the
  unresolvable element is skipped and logged at debug level. This applies to
  class-level prefix arrays (cartesian product of resolvable prefixes × method
  paths), method-level arrays, and constant concatenations (`BASE + "/path"` is
  supported; an unresolved term skips only that expression/element).

## Testing and verification

- Add `nvim/tests/java_endpoints_test.lua` in the existing headless test style
  (`nvim --headless -u NONE -l nvim/tests/java_endpoints_test.lua`) covering:
  - parser annotation capture stays compatible with existing tests;
  - extraction matrix: class prefix + method path, `value=`/`path=`/positional,
    multi-path arrays, literal concat, `BASE + "/path"` constant concatenation,
    same-file constants (simple, qualified, ambiguous/unknown/unresolvable
    skipped per element), HTTP methods and `method={...}`, `ANY`, separate rows
    per method, multi-line annotations, annotations in comments and strings
    ignored, non-controller classes ignored, nested/edge parentheses;
  - actual `rg` discovery test: run the real discovery command (or its exact
    pattern) against a temp directory containing a fully qualified
    `@org.springframework.web.bind.annotation.RestController` file and assert
    it is listed, while `@RestControllerAdvice` is not falsely matched;
  - HTTP method composition: class-level `POST` + method-level `@GetMapping`
    yields `GET` and `POST` entries; class-level multi-method + bare
    `@RequestMapping` yields the class methods; both empty yields `ANY`;
    duplicate entries collapsed;
  - coordinate test: a method-name line with a multi-byte prefix produces the
    correct `col_byte`/`col_cp`, and telescope preview `col = col_byte + 1`
    while `actions.jump` lands on the method name;
  - scope: current buffer's single project root is returned even with two
    active jdtls roots and a wider monorepo cwd; unnamed buffer fallback;
    `opts.root` override;
  - async/cache with injected `M.runtime`: rg list, memory cache hit avoids
    parsing, file mtime change reparses only that file, new/removed files
    update, a controller that removes its last mapping annotation yields no
    results and updates its cache entry to an empty list with the new
    `stat_sig`, disk cache reload after clearing the memory index (unchanged
    files not re-parsed), invalid/malformed disk cache is ignored and rebuilt,
    concurrent `find_async` calls for the same root share one in-flight scan
    and both callbacks receive the same result, repeated picker open while
    indexing opens only the latest picker; repeated open within 150 ms creates
    no second timer/notification, the old callback is ignored, no stale timer
    from the superseded request remains, and the latest request still
    receives results; progress timer is cleared on
    completion/error/cancel/reset; coroutine waits for async completion,
    error path.
- Existing `nvim/tests/java_test.lua` and `java_async_test.lua` must still pass.
- Manual check on a real Java project: open a controller/module in Neovim,
  run `:Endpoints`, verify cold timing, warm timing (target ≤100 ms on a
  service root), separate rows for multi-method mappings, and jumping to
  `/returnWarehouse/page` etc. Verify no background CPU when idle.

## Open decisions (defaults proposed)

- Keymap: `<leader>se` (unused under `<leader>s`; `sb`, `sc`, `st`, `sr`, `sR`,
  `sf`, `sp`, etc. are taken).
- Scope: the current buffer's single project root via
  `sources.get_root_for_path` (highest `.git`/build marker above the buffer
  path), rather than hardcoding the git root or unioning every jdtls/cwd root.
  Only an unnamed buffer falls back to `sources.get_roots()`.
- Command name: `:Endpoints`.
