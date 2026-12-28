# Java Route Search Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Add a Telescope picker that indexes Spring controller request mappings for the current service project and jumps to the chosen controller method.

**Architecture:** Extend the existing Java parser to expose annotation token ranges, add a pure `endpoint.parse_source` extractor and an async per-root index/cache module, then wrap it in a lazy-loaded Telescope picker exposed through `:Endpoints` and `<leader>se`.

**Tech Stack:** Neovim Lua, existing `core.java.lexer`/`parser`/`sources`/`actions`, Telescope, ripgrep, headless Lua tests.

**Spec:** `docs/superpowers/specs/2026-12-28-java-route-search-design.md`

## Global Constraints

- No startup work, no idle timers, no autocmds; indexing starts only when the picker is opened.
- Scope is the current buffer's single project root via `sources.get_root_for_path`; only unnamed buffers fall back to `sources.get_roots()`.
- One route entry represents exactly one HTTP method (or `ANY`); HTTP methods from class and method mappings combine by union.
- Entry coordinates: `col_byte` is 0-based UTF-8 byte offset for preview (`entry.col = col_byte + 1`); `col_cp` is 1-based codepoint column for `core.java.actions.jump`.
- Copied literal: controller prefilter pattern is `@([A-Za-z_][A-Za-z0-9_]*\.)*(RestController|Controller)\b`.
- Keep existing `java_test.lua` and `java_async_test.lua` passing; comments under `nvim/lua/lsp/` are untouched.
- Commit only after user request; this plan's execution leaves changes in the working tree unless asked to commit.

## Review Focus

- A controller whose file loses its last `Mapping` annotation must become zero routes, not keep cached rows; test with `@RestController`-only file after a mapped version.
- Qualified mapping/controller annotations (`@org.springframework...`) must be discovered and extracted; test with real `rg` and qualified annotation source.
- Constant expressions (`BASE + "/path"`, nested/qualified constants, unknown/ambiguous/unresolvable siblings) must skip only the affected path element; test each case.
- Multi-byte text before a method name must not skew preview vs jump columns; test `col_byte`, `col_cp`, and entry `col`.
- Repeated opens within the 150 ms progress window must create one scan timer/notification, ignore the superseded callback, and open only the latest picker; test with injected picker/timer runtime.

---

### Task 1: Parser annotations and project-root helper

**Files:**
- Modify: `nvim/lua/core/java/parser.lua`
- Modify: `nvim/lua/core/java/sources.lua`
- Test: `nvim/tests/java_endpoints_test.lua`

**Interfaces:**
- Produces parser annotation records on `node.annotations` for type nodes and method nodes (including constructors): `{ name, qualified_name, start_tok, end_tok, args_from, args_to }`, where `name` is the final dotted segment, `qualified_name` is the full dotted text, `start_tok` is the `@` token, `end_tok` is the last annotation token, and `args_from`/`args_to` are the `(`/`)` token indices or `nil`.
- Produces `sources.get_root_for_path(path, opts) -> string`, using the existing `walk_up_for_root` marker climb on the path's directory.

- [ ] **Step 1: Write failing tests**

Add `nvim/tests/java_endpoints_test.lua` with the existing headless test-harness style (script path setup, `test(name, fn)`, assertions, exit nonzero on failures) and tests:
- parse `@org.springframework.web.bind.annotation.RestController @RequestMapping("/a") class C { @GetMapping(path="/x") void m() {} }`; assert type annotations have `name = "RestController"`, qualified name, args ranges, and method annotation `name = "GetMapping"` with args; assert existing parser fields (`types`, `methods`, `name_tok`) remain.
- create temp project `svc/pom.xml` and `svc/module/src/A.java`; assert `sources.get_root_for_path(svc .. "/module/src/A.java")` equals normalized `svc`.
- run real `rg` with `routes` pattern? (pattern constant arrives in Task 3; here test `rg` command pattern literal from spec against two temp files: qualified `@org.springframework.web.bind.annotation.RestController` is listed, `@RestControllerAdvice` is not).

- [ ] **Step 2: Run tests to verify failure**

Run: `nvim --headless -u NONE -l nvim/tests/java_endpoints_test.lua`
Expected: FAIL because `sources.get_root_for_path` and `annotations` do not exist.

- [ ] **Step 3: Implement parser and sources changes**

In `parser.lua`, add `scan_mods(tokens, i, limit) -> next_i, annotations` that captures each annotation while skipping it, keep `skip_mods` behavior compatible, and thread captured annotations into top-level/nested type nodes and method nodes without changing `start_tok`/`end_tok` semantics used by formatting. In `sources.lua`, add `M.get_root_for_path(path, opts)` that resolves the runtime and calls `walk_up_for_root(dirname(normalize_path(path)), runtime) or dirname(...)`; reuse it inside `get_roots` for its buffer root calculation.

- [ ] **Step 4: Run tests and existing parser tests**

Run:
```sh
nvim --headless -u NONE -l nvim/tests/java_endpoints_test.lua
nvim --headless -u NONE -l nvim/tests/java_test.lua
```
Expected: new tests pass; existing suite still passes.

---

### Task 2: Pure route extraction (`endpoint.lua`)

**Files:**
- Create: `nvim/lua/core/java/endpoint.lua`
- Modify: `nvim/tests/java_endpoints_test.lua`

**Interfaces:**
- Produces `endpoint.parse_source(source, filename, root) -> route[]`, each route:
  `{ method, path, class_name, method_name, filename, lnum, col_byte, col_cp, display, ordinal }`.
- Produces `endpoint.CONTROLLER_PATTERN = '@([A-Za-z_][A-Za-z0-9_]*\\.)*(RestController|Controller)\\b'`.
- Extraction rules: controller types by simple/last annotation segment; class `@RequestMapping` prefix; method mappings `GetMapping/PostMapping/PutMapping/DeleteMapping/PatchMapping/RequestMapping`; positional/`value=`/`path=` attrs; string literals, `+` concat, brace arrays; same-file `static final String` constants with lexical simple-name lookup, unique suffix-qualified type lookup, cycle guard, and per-element skipping; HTTP methods union class+method, `ANY` only both empty; normalized path; one entry per resolved (path, method); deduplicate by method/path/class/method/line; sort by path, method, class, method.

- [ ] **Step 1: Write failing extraction tests**

Add tests covering:
- class prefix + method path; positional/`value=`/`path=`; multi-path array; literal `+` concat; `BASE + "/path"` constant concat; same-file `static final String` simple/qualified constants; ambiguous qualified type, unknown constant, and unresolvable array sibling skip only affected elements; nested/outer constant shadowing; multi-line annotations; annotations in comments/strings ignored; non-controller classes ignored; fully qualified mapping annotations.
- HTTP methods: fixed mapping methods; `method = RequestMethod.GET`; method array produces separate rows; class-level `POST` + method-level `@GetMapping` yields both `GET` and `POST`; class-level multi-method + bare `@RequestMapping` yields class methods; bare `@RequestMapping` both levels yields `ANY` with ordinal containing usual method names; duplicates collapse.
- coordinates/display: method line with a multi-byte prefix (e.g. `@GetMapping("/路径") void m() {}` or unicode before method) asserts `col_byte` (0-based byte), `col_cp` (1-based codepoint), display format, relative path field.

- [ ] **Step 2: Run tests to verify failure**

Run: `nvim --headless -u NONE -l nvim/tests/java_endpoints_test.lua`
Expected: FAIL because `routes` module functions are missing.

- [ ] **Step 3: Implement `endpoint.parse_source`**

Implement annotation argument parsing via token ranges and source slicing, same-file constant table scanning/type-body traversal, path evaluation/normalization, HTTP method union, coordinate conversion with `coordinates.byte_to_cp_col`, display/ordinal construction, dedup/sort. Use `vim.notify`/runtime debug for skipped unresolvable reasons without raising.

- [ ] **Step 4: Run extraction tests**

Run: `nvim --headless -u NONE -l nvim/tests/java_endpoints_test.lua`
Expected: all extraction tests PASS.

---

### Task 3: Project scope, discovery, cache and async flow (`endpoint.lua`)

**Files:**
- Modify: `nvim/lua/core/java/endpoint.lua`
- Modify: `nvim/tests/java_endpoints_test.lua`

**Interfaces:**
- Produces `endpoint.runtime` (injectable `run`, `stat`, `read_file`, `schedule`, `notify`, `make_timer`, `clear_timer`, `buffer_name`, `cwd`, `jdtls_roots`, `cache_dir`, `hash`) and `endpoint.get_runtime(opts)`.
- Produces `endpoint.get_roots(opts) -> string[]`: `opts.root` override, else current buffer path's single root via `sources.get_root_for_path`, else `sources.get_roots(opts)` fallback for unnamed buffers.
- Produces `endpoint.find_async(opts, cb)` with `cb(entries, err)`; per-root in-memory and disk cache at `stdpath("cache")/java/endpoints/<sha256(root)>.json`, versioned `CACHE_VERSION`, atomic write; per-root shared in-flight scan, single one-shot progress timer (`PROGRESS_DELAY_MS = 150`) with `notified` guard, cleared on completion/error/cancel/reset; files cached empty with new `stat_sig` when no `Mapping` substring; removed files dropped; changed files parsed in scheduled batches; disk cache ignored/rebuilt when malformed/wrong version; concurrent same-root calls join one scan.
- Produces `endpoint.reset()` clearing memory state/timers and `endpoint.invalidate(target)`.

- [ ] **Step 1: Write failing scope/cache/async tests**

Add tests:
- scope with injected `buffer_name`, `cwd`, `jdtls_roots`: two jdtls roots + wider monorepo cwd yields only buffer's service root; unnamed buffer falls back to union; `opts.root` override.
- async with injected `run`/`schedule`/timer runtime and real temp files/cache dir: `rg` command includes exact pattern; cold parse; memory cache hit avoids `read_file`; mtime/size change reparses only changed file; new/removed files update; controller losing last `Mapping` gives zero routes and updated `stat_sig`; disk cache reload after `reset()` avoids parsing unchanged files; malformed/version-mismatched disk cache ignored and rebuilt; concurrent same-root `find_async` shares one `run` and both callbacks get same result; repeated picker/timer scenario (150 ms timer fires, notified once, cleanup on complete/error/reset); error path.
- run real `rg` discovery through the module pattern against temp files for qualified controller and `@RestControllerAdvice` exclusion.

- [ ] **Step 2: Run tests to verify failure**

Run: `nvim --headless -u NONE -l nvim/tests/java_endpoints_test.lua`
Expected: FAIL because scope/async APIs are missing.

- [ ] **Step 3: Implement scope/discovery/cache/async**

Implement deterministic stat signature (`<mtime sec>.<nsec>:<size>`), disk load/save with version+root validation and atomic temp-file rename, per-root index/scan state, `rg` listing + batched file processing with `vim.schedule` yielding, progress timer ownership by shared scan (not picker request), coalesced waiters, cleanup on error/reset/invalidate.

- [ ] **Step 4: Run tests**

Run: `nvim --headless -u NONE -l nvim/tests/java_endpoints_test.lua`
Expected: all scope/cache/async tests PASS.

---

### Task 4: Picker, commands and mappings

**Files:**
- Modify: `nvim/lua/core/java/endpoint.lua` (Telescope picker section)
- Modify: `nvim/lua/core/java/init.lua`
- Modify: `nvim/lua/core/commands.lua`
- Modify: `nvim/lua/core/which-key.lua`
- Modify: `nvim/tests/java_endpoints_test.lua`

**Interfaces:**
- Produces `endpoint.open(opts)` with `opts.query` optional; injectable `endpoint.runtime` for tests (`find`, `present`, `notify`, `jump`).
- Picker keeps at most one active picker and monotonic request sequence; latest request opens picker; previous picker closed; selecting row calls `core.java.actions.jump`; entry maker maps `path = filename`, `lnum`, `col = col_byte + 1`.
- `:Endpoints [query]` command joins args with spaces and calls `require("core.java").open_endpoints({ query = ... })` when nonempty.
- `<leader>se` mapping desc `"REST Endpoints"` runs `:Endpoints<CR>`.
- `core.java` exports `open_endpoints` and `find_endpoints_async`.

- [ ] **Step 1: Write failing picker/integration tests**

Add tests using injected runtime:
- `open({query="foo"})` passes query; `present` receives entry maker fields with `col = col_byte + 1`; selecting an entry invokes jump with route value and closes picker; jump error notifies.
- repeated open while first find pending: second request ignored first callback, only latest present called, no duplicate timer/notify; old picker handle closed when opening again; shared find callback arrives twice—only latest acts.
- verify `core.java.open_endpoints` and `find_endpoints_async` exist when modules load under test package.path (stub `core.java.init` dependencies or require only facade after ensuring routes modules load; avoid Telescope load at require time).

- [ ] **Step 2: Run tests to verify failure**

Run: `nvim --headless -u NONE -l nvim/tests/java_endpoints_test.lua`
Expected: FAIL because picker/integration exports are missing.

- [ ] **Step 3: Implement picker, commands, mapping, facade exports**

Implement lazy Telescope requires inside `default_present`, entry maker, selection/jump error handling, initial query handling, request sequence/close-previous logic, command and which-key entries, and `init.lua` exports. Do not create timers in picker; rely on routes scan timer.

- [ ] **Step 4: Run full route tests**

Run: `nvim --headless -u NONE -l nvim/tests/java_endpoints_test.lua`
Expected: all tests PASS.

---

### Task 5: Full verification

- [ ] **Step 1: Run all Java and herdr tests**

Run:
```sh
nvim --headless -u NONE -l nvim/tests/java_endpoints_test.lua
nvim --headless -u NONE -l nvim/tests/java_test.lua
nvim --headless -u NONE -l nvim/tests/java_async_test.lua
nvim --headless -u NONE -l nvim/tests/herdr_test.lua
python3 nvim/tests/herdr_integration_test.py
```
Expected: every test prints PASS/ok and exits 0.

- [ ] **Step 2: Manual real-project check**

Open a Java controller/module in the real workspace if available, run `:Endpoints`, check cold vs warm timing target (~100 ms warm service root), search `/returnWarehouse/page` and jump to method, verify no stale mappings after removing mapping annotation, and confirm no background CPU when idle. Record what was actually observed.

- [ ] **Step 3: Code review handoff**

Send the implementation diff to the Codex reviewer (`codex-reviewer` in herdr, model `group/gpt-6-luna`) and address blocking findings before reporting completion.
