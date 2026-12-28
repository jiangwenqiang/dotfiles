#!/usr/bin/env nvim -l
-- Headless async/cache/integration tests for Java reference resolution,
-- copy request injection and Telescope smart-find integration.
-- Run from the repository root:
--   nvim --headless -u NONE -l nvim/tests/java_async_test.lua

local script = debug.getinfo(1, "S").source:sub(2)
local test_dir = vim.fn.fnamemodify(script, ":p:h")
local nvim_root = vim.fn.fnamemodify(test_dir, ":h")
package.path = nvim_root .. "/lua/?.lua;" .. nvim_root .. "/lua/?/init.lua;" .. package.path

local resolver = require("core.java.resolver")
local sources = require("core.java.sources")
local actions = require("core.java.actions")
local telescope = require("core.java.telescope")
local parser = require("core.java.parser")
local coordinates = require("core.java.coordinates")
local copy = require("lsp.jdtls.copy")

local passed, failed = 0, 0

local function fail(msg)
  error(msg, 2)
end

local function assert_eq(actual, expected, msg)
  local same = actual == expected
  if type(actual) == "table" and type(expected) == "table" then
    same = vim.deep_equal(actual, expected)
  end
  if not same then
    fail((msg or "assertion failed") .. ": expected " .. vim.inspect(expected) .. ", got " .. vim.inspect(actual))
  end
end

local function assert_true(value, msg)
  if not value then
    fail(msg or "expected truthy value")
  end
end

local function assert_false(value, msg)
  if value then
    fail(msg or "expected falsey value")
  end
end

local function assert_match(value, pattern, msg)
  if type(value) ~= "string" or not value:match(pattern) then
    fail((msg or "pattern mismatch") .. ": " .. vim.inspect(value) .. " !~ " .. pattern)
  end
end

local function test(name, fn)
  local ok, err = pcall(fn)
  if ok then
    passed = passed + 1
    print("ok - " .. name)
  else
    failed = failed + 1
    print("FAIL - " .. name .. ": " .. tostring(err))
  end
end

local function write_file(path, content)
  vim.fn.mkdir(vim.fn.fnamemodify(path, ":h"), "p")
  local f = assert(io.open(path, "w"))
  f:write(content)
  f:close()
end

local function cmd_has(cmd, needle)
  for _, v in ipairs(cmd) do
    if v == needle then
      return true
    end
  end
  return false
end

local test_tmp = vim.fn.tempname()
vim.fn.mkdir(test_tmp, "p")

local function make_root(name)
  local root = test_tmp .. "/" .. name
  write_file(root .. "/pom.xml", "<project/>\n")
  return root
end

local function base_runtime(root, extra)
  local d = {
    buffer_name = function()
      return root .. "/src/Main.java"
    end,
    cwd = function()
      return root
    end,
    jdtls_roots = function()
      return {}
    end,
    schedule = function(fn)
      fn()
    end,
    now = function()
      return 100
    end,
  }
  if extra then
    for k, v in pairs(extra) do
      d[k] = v
    end
  end
  return d
end

-- ---------------------------------------------------------------------------
-- Process runner: async delay, timeout fallback, missing rg fallback
-- ---------------------------------------------------------------------------

test("delayed rg callback is non-blocking and resolves after completion", function()
  local root = make_root("delayed")
  local jpath = root .. "/src/p/C.java"
  write_file(jpath, "package p; public class C { void m() {} }\n")
  resolver.reset()
  local saved_cb
  local run_calls = 0
  local runtime = base_runtime(root, {
    run = function(cmd, opts, cb)
      run_calls = run_calls + 1
      assert_true(cmd_has(cmd, "--files"))
      assert_eq(opts.timeout, sources.SCAN_TIMEOUT_MS)
      saved_cb = cb
    end,
  })
  local result
  resolver.resolve_async("p.C#m", function(res)
    result = res
  end, { runtime = runtime })
  assert_eq(run_calls, 1)
  assert_eq(result, nil, "resolution must wait for async scan")
  saved_cb({ code = 0, signal = 0, stdout = "src/p/C.java\n", stderr = "" })
  assert_true(result ~= nil)
  assert_true(result.ok, result.err)
  assert_eq(#result.candidates, 1)
  assert_match(result.candidates[1].filename, "C%.java$")
end)

test("rg timeout triggers fallback to vim.fs.dir and ignores late callback", function()
  local root = make_root("timeout")
  write_file(root .. "/src/p/T.java", "package p; public class T { void m() {} }\n")
  resolver.reset()
  local timer_fn
  local late_cb
  local runtime = base_runtime(root, {
    run = function(cmd, opts, cb)
      assert_eq(opts.timeout, sources.SCAN_TIMEOUT_MS)
      late_cb = cb
      -- never call cb; simulate hang
    end,
    make_timer = function(fn, ms)
      assert_eq(ms, sources.SCAN_TIMEOUT_MS)
      timer_fn = fn
      return "fake-timer"
    end,
    clear_timer = function(_) end,
  })
  local result
  resolver.resolve_async("p.T#m", function(res)
    result = res
  end, { runtime = runtime })
  assert_true(type(timer_fn) == "function")
  assert_eq(result, nil)
  timer_fn()
  assert_true(result ~= nil)
  assert_true(result.ok, result.err)
  assert_eq(#result.candidates, 1)
  -- late rg callback after timeout must be ignored
  late_cb({ code = 0, signal = 0, stdout = "", stderr = "" })
  assert_eq(#result.candidates, 1)
end)

test("rg --files exit 1 is an empty scan, not a fallback directory walk", function()
  local root = make_root("rg-empty")
  resolver.reset()
  local run_calls = 0
  local fs_dir_calls = 0
  local runtime = base_runtime(root, {
    run = function(cmd, opts, cb)
      run_calls = run_calls + 1
      if cmd_has(cmd, "--files") then
        cb({ code = 1, signal = 0, stdout = "", stderr = "" })
      elseif cmd_has(cmd, "-l") then
        cb({ code = 1, signal = 0, stdout = "", stderr = "" })
      else
        fail("unexpected command")
      end
    end,
    fs_dir = function()
      fs_dir_calls = fs_dir_calls + 1
      error("fs_dir fallback should not run for an empty rg result")
    end,
  })
  local res = resolver.resolve_sync("p.Missing#m", { runtime = runtime, wait_timeout = 5000 })
  assert_false(res.ok)
  assert_eq(res.kind, "not_found")
  assert_eq(fs_dir_calls, 0)
  assert_true(run_calls >= 1)
end)

test("missing rg falls back to vim.fs.dir recursion", function()
  local root = make_root("no-rg")
  write_file(root .. "/src/a/b/Fallback.java", "package p; public class Fallback { void go() {} }\n")
  resolver.reset()
  local calls = {}
  local runtime = base_runtime(root, {
    run = function(cmd, opts, cb)
      calls[#calls + 1] = cmd
      cb({ code = 127, signal = 0, stdout = "", stderr = "rg not found" })
    end,
  })
  local res = resolver.resolve_sync("p.Fallback#go", { runtime = runtime, wait_timeout = 5000 })
  assert_true(res and res.ok, res and res.err)
  assert_eq(#res.candidates, 1)
  assert_eq(#calls, 1)
end)

test("missing rg fallback scan yields between directories", function()
  local root = make_root("async-fs")
  write_file(root .. "/src/p/Fallback.java", "package p; public class Fallback { void go() {} }\n")
  write_file(root .. "/src/p/Sub.java", "package p; public class Sub {}\n")
  sources.reset()
  local queue = {}
  local runtime = base_runtime(root, {
    run = function(cmd, opts, cb)
      cb({ code = 127, signal = 0, stdout = "", stderr = "rg not found" })
    end,
    schedule = function(fn)
      queue[#queue + 1] = fn
    end,
  })
  local got
  sources.get_files_async(root, { runtime = runtime }, function(files)
    got = files
  end)
  local steps = 0
  while not got and #queue > 0 and steps < 100 do
    local fn = table.remove(queue, 1)
    fn()
    steps = steps + 1
  end
  assert_true(got ~= nil, "fallback scan did not finish")
  assert_true(steps >= 2, "fallback scan must yield across scheduled steps")
  local names = {}
  for _, f in ipairs(got) do
    names[vim.fn.fnamemodify(f, ":t")] = true
  end
  assert_true(names["Fallback.java"])
  assert_true(names["Sub.java"])
end)

test("fallback fs scan batches wide directories and sorts asynchronously", function()
  local root = make_root("wide-fs")
  resolver.reset()
  local entries = {}
  for i = 1, 700 do
    entries[i] = string.format("F%04d.java", 701 - i)
  end
  local queue = {}
  local runtime = base_runtime(root, {
    run = function(cmd, opts, cb)
      cb({ code = 127, signal = 0, stdout = "", stderr = "rg not found" })
    end,
    schedule = function(fn)
      queue[#queue + 1] = fn
    end,
    fs_dir = function(dir)
      if dir ~= root then
        return function()
          return nil
        end
      end
      local idx = 0
      return function()
        idx = idx + 1
        local name = entries[idx]
        if name then
          return name, "file"
        end
        return nil
      end
    end,
  })
  local got
  sources.get_files_async(root, { runtime = runtime }, function(files)
    got = files
  end)
  local steps = 0
  while not got and #queue > 0 and steps < 200 do
    table.remove(queue, 1)()
    steps = steps + 1
  end
  assert_true(got ~= nil, "wide fallback scan did not finish")
  assert_eq(#got, 700)
  assert_true(steps > 4, "wide scan and sort must yield in batches, steps=" .. steps)
  for i = 2, #got do
    assert_true(got[i - 1] <= got[i], "fallback files must be sorted")
  end
end)

test("rg --files success parses and sorts output in batches", function()
  local root = make_root("wide-rg")
  resolver.reset()
  local lines = {}
  for i = 1, 700 do
    lines[i] = string.format("src/F%04d.java", 701 - i)
  end
  local stdout = table.concat(lines, "\n") .. "\n"
  local queue = {}
  local runtime = base_runtime(root, {
    run = function(cmd, opts, cb)
      cb({ code = 0, signal = 0, stdout = stdout, stderr = "" })
    end,
    schedule = function(fn)
      queue[#queue + 1] = fn
    end,
  })
  local got
  sources.get_files_async(root, { runtime = runtime }, function(files)
    got = files
  end)
  local steps = 0
  while not got and #queue > 0 and steps < 200 do
    table.remove(queue, 1)()
    steps = steps + 1
  end
  assert_true(got ~= nil, "rg output scan did not finish")
  assert_eq(#got, 700)
  assert_true(steps > 4, "rg output parse/sort must yield in batches, steps=" .. steps)
  for i = 2, #got do
    assert_true(got[i - 1] <= got[i], "rg files must be sorted")
  end
end)

test("content search batches output and stops at candidate cap", function()
  local root = make_root("content-cap")
  sources.reset()
  local lines = {}
  for i = 1, 1000 do
    lines[i] = string.format("src/F%04d.java", i)
  end
  local stdout = table.concat(lines, "\n") .. "\n"
  local queue = {}
  local runtime = base_runtime(root, {
    run = function(cmd, opts, cb)
      assert_true(cmd_has(cmd, "-l"))
      cb({ code = 0, signal = 0, stdout = stdout, stderr = "" })
    end,
    schedule = function(fn)
      queue[#queue + 1] = fn
    end,
  })
  local got
  sources.content_search_async({ root }, { "Missing" }, { runtime = runtime, max_results = 300 }, function(files)
    got = files
  end)
  local steps = 0
  while not got and #queue > 0 and steps < 100 do
    table.remove(queue, 1)()
    steps = steps + 1
  end
  assert_true(got ~= nil, "content search did not finish")
  assert_eq(#got, 301)
  assert_true(steps > 3, "content output must be batched, steps=" .. steps)
end)

test("large file list merge and basename filtering yield in batches", function()
  local root = make_root("wide-filter")
  local jpath = root .. "/src/p/Many.java"
  write_file(jpath, "package p; public class Many { void m() {} }\n")
  resolver.reset()
  local files = {}
  for i = 1, 1200 do
    files[#files + 1] = root .. "/src/p/Other" .. i .. ".java"
  end
  files[#files + 1] = jpath
  files[#files + 1] = files[1]
  local norm_root = sources.normalize_path(root)
  sources.file_cache[norm_root] = { files = files, scanned_at = 100, scanning = false, waiters = {} }
  local queue = {}
  local runtime = base_runtime(root, {
    schedule = function(fn)
      queue[#queue + 1] = fn
    end,
  })
  local res
  resolver.resolve_async("p.Many#m", function(r)
    res = r
  end, { runtime = runtime })
  local steps = 0
  while not res and #queue > 0 and steps < 500 do
    table.remove(queue, 1)()
    steps = steps + 1
  end
  assert_true(res ~= nil, "resolution did not finish")
  assert_true(res.ok, res.err)
  assert_eq(#res.candidates, 1)
  assert_match(res.candidates[1].filename, "Many%.java$")
  assert_true(steps > 5, "merge/filter must yield in batches, steps=" .. steps)
end)

-- ---------------------------------------------------------------------------
-- Cache behavior
-- ---------------------------------------------------------------------------

test("stale-while-revalidate succeeds from stale cache and refreshes independently", function()
  local root = make_root("stale")
  local jpath = root .. "/src/p/A.java"
  write_file(jpath, "package p; public class A { void m() {} }\n")
  resolver.reset()
  local norm = sources.normalize_path(jpath)
  sources.file_cache[sources.normalize_path(root)] = {
    files = { norm },
    scanned_at = 0,
    scanning = false,
    waiters = {},
  }
  local saved_cb
  local scan_calls = 0
  local runtime = base_runtime(root, {
    run = function(cmd, opts, cb)
      scan_calls = scan_calls + 1
      saved_cb = cb
    end,
  })
  local res = resolver.resolve_sync("p.A#m", { runtime = runtime, wait_timeout = 5000 })
  assert_true(res and res.ok, res and res.err)
  assert_eq(#res.candidates, 1)
  -- background rescan started but did not block resolution
  assert_eq(scan_calls, 1)
  assert_eq(sources.file_cache[sources.normalize_path(root)].scanned_at, 0)
  saved_cb({ code = 0, signal = 0, stdout = "src/p/A.java\n", stderr = "" })
  local entry = sources.file_cache[sources.normalize_path(root)]
  assert_eq(entry.scanned_at, 100)
  assert_eq(entry.files, { norm })
  assert_false(entry.scanning)
end)

test("cache miss refreshes roots and retries exactly once", function()
  local root = make_root("retry")
  local new_path = root .. "/src/p/New.java"
  write_file(new_path, "package p; public class New { void m() {} }\n")
  resolver.reset()
  local norm_root = sources.normalize_path(root)
  sources.file_cache[norm_root] = { files = {}, scanned_at = 100, scanning = false, waiters = {} }
  local list_calls, content_calls = 0, 0
  local runtime = base_runtime(root, {
    run = function(cmd, opts, cb)
      if cmd_has(cmd, "--files") then
        list_calls = list_calls + 1
        cb({ code = 0, signal = 0, stdout = "src/p/New.java\n", stderr = "" })
      elseif cmd_has(cmd, "-l") then
        content_calls = content_calls + 1
        cb({ code = 1, signal = 0, stdout = "", stderr = "" })
      else
        fail("unexpected command")
      end
    end,
  })
  local res = resolver.resolve_sync("p.New#m", { runtime = runtime, wait_timeout = 5000 })
  assert_true(res and res.ok, res and res.err)
  assert_eq(#res.candidates, 1)
  assert_eq(list_calls, 1)
  assert_eq(content_calls, 1)

  -- Still missing: whole attempt retries once (content search again), then stops.
  resolver.reset()
  sources.file_cache[norm_root] = { files = {}, scanned_at = 100, scanning = false, waiters = {} }
  list_calls, content_calls = 0, 0
  local runtime2 = base_runtime(root, {
    run = function(cmd, opts, cb)
      if cmd_has(cmd, "--files") then
        list_calls = list_calls + 1
        cb({ code = 0, signal = 0, stdout = "", stderr = "" })
      elseif cmd_has(cmd, "-l") then
        content_calls = content_calls + 1
        cb({ code = 1, signal = 0, stdout = "", stderr = "" })
      end
    end,
  })
  local res2 = resolver.resolve_sync("p.Missing#m", { runtime = runtime2, wait_timeout = 5000 })
  assert_false(res2.ok)
  assert_eq(res2.kind, "not_found")
  assert_eq(list_calls, 1, "refresh should run once")
  assert_eq(content_calls, 2, "initial attempt + one retry")
end)

test("parsed metadata cache is keyed by path + mtime + size", function()
  local root = test_tmp .. "/meta"
  local path = root .. "/A.java"
  write_file(path, "package p; public class A { void m() {} }\n")
  resolver.reset()
  local st = { mtime = 10, size = 5 }
  local reads = 0
  local runtime = {
    stat = function(_)
      return st
    end,
    read_file = function(p)
      reads = reads + 1
      local f = assert(io.open(p, "rb"))
      local data = f:read("*a")
      f:close()
      return data
    end,
  }
  local a = sources.get_source_info(path, { runtime = runtime })
  local b = sources.get_source_info(path, { runtime = runtime })
  assert_true(a.parse.ok)
  assert_true(a == b)
  assert_eq(reads, 1)
  st = { mtime = 11, size = 5 }
  local c = sources.get_source_info(path, { runtime = runtime })
  assert_true(c.parse.ok)
  assert_eq(reads, 2)
  st = { mtime = 11, size = 6 }
  local d = sources.get_source_info(path, { runtime = runtime })
  assert_true(d.parse.ok)
  assert_eq(reads, 3)
end)

test("parsed metadata cache is bounded LRU", function()
  resolver.reset()
  local count = 0
  local runtime = {
    stat = function(path)
      return { mtime = 1, size = 1, path = path }
    end,
    read_file = function()
      count = count + 1
      return "package p; class C { void m() {} }\n"
    end,
  }
  for i = 1, sources.PARSE_CACHE_MAX + 5 do
    sources.get_source_info("/tmp/meta-" .. i .. ".java", { runtime = runtime })
  end
  assert_true(#sources.parse_cache_order <= sources.PARSE_CACHE_MAX)
  assert_eq(#sources.parse_cache_order, sources.PARSE_CACHE_MAX)
  assert_eq(sources.parse_cache["/tmp/meta-1.java|1:1"], nil, "oldest entry evicted")
  assert_true(sources.parse_cache["/tmp/meta-" .. (sources.PARSE_CACHE_MAX + 5) .. ".java|1:1"] ~= nil)
end)

test("generation token discards stale callbacks after cancellation", function()
  local root = make_root("cancel")
  write_file(root .. "/src/p/A.java", "package p; public class A { void m() {} }\n")
  resolver.reset()
  local saved_cb
  local delayed_run = true
  local runtime = base_runtime(root, {
    run = function(cmd, opts, cb)
      if delayed_run then
        saved_cb = cb
      else
        cb({ code = 0, signal = 0, stdout = "src/p/A.java\n", stderr = "" })
      end
    end,
  })
  local old_result
  local token = resolver.resolve_async("p.A#m", function(res)
    old_result = res
  end, { runtime = runtime })
  assert_true(type(token) == "number")
  resolver.cancel()
  assert_false(resolver.is_current(token))
  saved_cb({ code = 0, signal = 0, stdout = "src/p/A.java\n", stderr = "" })
  assert_eq(old_result, nil, "stale callback must not run")

  delayed_run = false
  local new_result
  resolver.resolve_async("p.A#m", function(res)
    new_result = res
  end, { runtime = runtime })
  assert_true(new_result and new_result.ok, new_result and new_result.err)
  assert_eq(#new_result.candidates, 1)
end)

-- ---------------------------------------------------------------------------
-- Copy async request injection
-- ---------------------------------------------------------------------------

test("copy supports asynchronous injected jdtls request", function()
  local src = [[
package com.example;
public class Outer {
  void method() { int local = 0; }
}
]]
  local function find_cursor(needle)
    local i = assert(src:find(needle, 1, true))
    local before = src:sub(1, i - 1)
    local row = 1
    local last_nl = 0
    for p in before:gmatch("()\n") do
      row = row + 1
      last_nl = p
    end
    return { lnum = row, col = i - 1 - last_nl }
  end
  local saved
  local register
  local msg
  copy.copy({
    client = { offset_encoding = "utf-16" },
    request = function(_, _, cb)
      saved = cb
    end,
    params = "{}",
    source = src,
    cursor = find_cursor("local = 0"),
    setreg = function(_, v)
      register = v
    end,
    notify = function(m)
      msg = m
    end,
  })
  assert_eq(register, nil, "callback not yet invoked")
  saved(nil, "com.example.Outer.method.local")
  assert_eq(register, "com.example.Outer#method.local")
  assert_eq(msg, "Copied: com.example.Outer#method.local")
end)

local function async_find_cursor(src, needle, nth)
  nth = nth or 1
  local count = 0
  local start = 1
  while true do
    local i = src:find(needle, start, true)
    if not i then
      error("needle not found: " .. needle)
    end
    count = count + 1
    if count == nth then
      local before = src:sub(1, i - 1)
      local row = 1
      local last_nl = 0
      for p in before:gmatch("()\n") do
        row = row + 1
        last_nl = p
      end
      return { lnum = row, col = i - 1 - last_nl }
    end
    start = i + 1
  end
end

local function lsp_range_for(src, needle, nth, encoding)
  local cur = async_find_cursor(src, needle, nth)
  local line = coordinates.split_lines(src)[cur.lnum] or ""
  local start_char = coordinates.byte_col_to_lsp_col(line, cur.col, encoding or "utf-16")
  local end_char = coordinates.byte_col_to_lsp_col(line, cur.col + #needle, encoding or "utf-16")
  assert_true(start_char and end_char, "range conversion failed for " .. needle)
  return {
    start = { line = cur.lnum - 1, character = start_char },
    ["end"] = { line = cur.lnum - 1, character = end_char },
  }
end

local function target_location(path, src, needle, nth, encoding)
  return {
    uri = vim.uri_from_fname(path),
    range = lsp_range_for(src, needle, nth, encoding),
  }
end

local function fake_timer()
  local state = {}
  return {
    make_timer = function(fn, ms)
      state.fn = fn
      state.ms = ms
      state.handle = {}
      return state.handle
    end,
    clear_timer = function(handle)
      if handle == state.handle then
        state.cleared = true
      end
    end,
    fire = function()
      if state.fn then
        state.fn()
      end
    end,
    delay = function()
      return state.ms
    end,
    cleared = function()
      return state.cleared == true
    end,
  }
end

test("copy semantic fallback defers target reads and uses captured snapshot", function()
  local root = test_tmp .. "/copy-b"
  local handler_path = root .. "/Handler.java"
  local target_path = root .. "/CxPoItemSetBean.java"
  local handler_src = [[
package com.example;
class Handler {
  void handle() {
    CxPoItemSetBean bean = null;
    bean.setsManual();
  }
}
]]
  local target_src = [[
package com.example;
class CxPoItemSetBean {
  void setsManual() {}
}
]]
  write_file(handler_path, handler_src)
  write_file(target_path, target_src)
  local target_parse = parser.parse(target_src)
  local target_lines = coordinates.split_lines(target_src)
  local cursor = async_find_cursor(handler_src, "setsManual", 1)
  local expected_line = cursor.lnum - 1
  local original_line = coordinates.split_lines(handler_src)[cursor.lnum]
  local expected_char = coordinates.byte_col_to_lsp_col(original_line, cursor.col, "utf-16")
  local original_buf = vim.api.nvim_get_current_buf()
  local ft = fake_timer()
  local exec_cb, def_cb, def_params, scheduled_fn
  local reads = 0
  local preferred_seen
  local registers, notes = {}, {}
  copy.copy({
    client = { offset_encoding = "utf-16" },
    uri = vim.uri_from_fname(handler_path),
    source = handler_src,
    cursor = cursor,
    request = function(_, _, cb)
      exec_cb = cb
    end,
    definition_request = function(_, position_params, cb)
      def_params = position_params
      def_cb = cb
    end,
    schedule = function(fn)
      scheduled_fn = fn
    end,
    get_buffer_source = function(_, preferred, max_bytes)
      preferred_seen = preferred
      assert_eq(max_bytes, copy.MAX_TARGET_BYTES)
      return nil, "not_found"
    end,
    get_source_info = function(path, opts)
      reads = reads + 1
      assert_eq(path, vim.uv.fs_realpath(target_path))
      assert_eq(opts.max_bytes, copy.MAX_TARGET_BYTES)
      return { parse = target_parse, lines = target_lines, filename = path }
    end,
    setreg = function(_, value)
      registers[#registers + 1] = value
    end,
    notify = function(message, level)
      notes[#notes + 1] = { message = message, level = level }
    end,
    make_timer = ft.make_timer,
    clear_timer = ft.clear_timer,
  })
  assert_true(exec_cb, "executeCommand callback captured")
  -- Cursor and current buffer move before the FQN response arrives.
  cursor.lnum = 1
  cursor.col = 0
  local other_buf = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_set_current_buf(other_buf)
  local ok_exec, exec_err = pcall(exec_cb, nil, "com.example.CxPoItemSetBean.setsManual")
  if vim.api.nvim_buf_is_valid(other_buf) then
    vim.api.nvim_buf_delete(other_buf, { force = true })
  end
  vim.api.nvim_set_current_buf(original_buf)
  if not ok_exec then
    error(exec_err, 0)
  end
  assert_true(def_cb, "definition request uses snapshot params")
  assert_eq(def_params.textDocument.uri, vim.uri_from_fname(handler_path))
  assert_eq(def_params.position.line, expected_line)
  assert_eq(def_params.position.character, expected_char)
  assert_eq(reads, 0, "LSP callback does no source read")
  def_cb(nil, target_location(target_path, target_src, "setsManual", 1, "utf-16"))
  assert_eq(reads, 0, "definition callback defers source work via schedule")
  assert_true(scheduled_fn, "source processing scheduled")
  scheduled_fn()
  assert_eq(preferred_seen, original_buf, "loaded buffer lookup receives snapshot bufnr")
  assert_eq(reads, 1, "scheduled source read")
  assert_eq(#registers, 1, "one register write")
  assert_eq(registers[1], "com.example.CxPoItemSetBean#setsManual")
  assert_eq(#notes, 1, "one notification")
  assert_eq(notes[1].message, "Copied: com.example.CxPoItemSetBean#setsManual")
  assert_true(ft.cleared(), "timer cleared on completion")
end)

test("copy A-resolved results skip the definition oracle", function()
  local handler_src = [[
package com.example;
class Handler {
  void handle() {
    CxPoItemSetBean bean = null;
    bean.setsManual();
  }
}
]]
  local def_calls = 0
  local register
  local ft = fake_timer()
  copy.copy({
    client = { offset_encoding = "utf-16" },
    uri = "file:///snapshot/Handler.java",
    source = handler_src,
    cursor = async_find_cursor(handler_src, "setsManual", 1),
    request = function(_, _, cb)
      cb(nil, "com.example.Handler.handle")
    end,
    definition_request = function()
      def_calls = def_calls + 1
    end,
    schedule = function(fn)
      fn()
    end,
    setreg = function(_, value)
      register = value
    end,
    notify = function() end,
    make_timer = ft.make_timer,
    clear_timer = ft.clear_timer,
  })
  assert_eq(register, "com.example.Handler#handle")
  assert_eq(def_calls, 0)
  assert_eq(ft.delay(), nil, "no definition timer created")
end)

test("copy definition timeout copies raw and ignores late callbacks", function()
  local root = test_tmp .. "/copy-timeout"
  local target_path = root .. "/Target.java"
  local target_src = "package com.example;\nclass Target {\n  void setsManual() {}\n}\n"
  write_file(target_path, target_src)
  local handler_src = [[
package com.example;
class Handler {
  void handle() {
    CxPoItemSetBean bean = null;
    bean.setsManual();
  }
}
]]
  local ft = fake_timer()
  local def_cb, schedule_calls = nil, 0
  local registers, notes = {}, {}
  copy.copy({
    client = { offset_encoding = "utf-16" },
    uri = "file:///snapshot/Handler.java",
    source = handler_src,
    cursor = async_find_cursor(handler_src, "setsManual", 1),
    request = function(_, _, cb)
      cb(nil, "com.example.CxPoItemSetBean.setsManual")
    end,
    definition_request = function(_, _, cb)
      def_cb = cb
    end,
    schedule = function(fn)
      schedule_calls = schedule_calls + 1
      fn()
    end,
    setreg = function(_, value)
      registers[#registers + 1] = value
    end,
    notify = function(message)
      notes[#notes + 1] = message
    end,
    make_timer = ft.make_timer,
    clear_timer = ft.clear_timer,
  })
  assert_true(def_cb)
  assert_eq(ft.delay(), copy.DEFINITION_TIMEOUT_MS)
  assert_eq(#registers, 0, "waiting for definition")
  ft.fire()
  assert_eq(#registers, 1)
  assert_eq(registers[1], "com.example.CxPoItemSetBean.setsManual")
  assert_eq(notes[1], "Copied: com.example.CxPoItemSetBean.setsManual")
  assert_true(ft.cleared())
  def_cb(nil, target_location(target_path, target_src, "setsManual", 1, "utf-16"))
  assert_eq(schedule_calls, 0, "late callback after timeout is ignored")
  assert_eq(#registers, 1)
  assert_eq(registers[1], "com.example.CxPoItemSetBean.setsManual")
end)

test("newer copy invalidates stale execute and definition callbacks", function()
  local root = test_tmp .. "/copy-stale"
  local target_path = root .. "/Target.java"
  local target_src = "package com.example;\nclass Target {\n  void setsManual() {}\n}\n"
  write_file(target_path, target_src)
  local handler_src = [[
package com.example;
class Handler {
  void handle() {
    CxPoItemSetBean bean = null;
    bean.setsManual();
  }
}
]]
  local registers = {}
  local old_exec_cb
  local ft = fake_timer()
  local base = {
    client = { offset_encoding = "utf-16" },
    uri = "file:///snapshot/Handler.java",
    source = handler_src,
    cursor = async_find_cursor(handler_src, "setsManual", 1),
    schedule = function(fn)
      fn()
    end,
    setreg = function(_, value)
      registers[#registers + 1] = value
    end,
    notify = function() end,
    make_timer = ft.make_timer,
    clear_timer = ft.clear_timer,
  }
  local opts_old_exec = vim.tbl_extend("force", {}, base, {
    request = function(_, _, cb)
      old_exec_cb = cb
    end,
    definition_request = function() end,
  })
  copy.copy(opts_old_exec)
  copy.copy(vim.tbl_extend("force", {}, base, {
    request = function(_, _, cb)
      cb(nil, "com.example.Handler.handle")
    end,
    definition_request = function() end,
  }))
  assert_eq(#registers, 1)
  assert_eq(registers[1], "com.example.Handler#handle")
  old_exec_cb(nil, "com.example.CxPoItemSetBean.setsManual")
  assert_eq(#registers, 1, "stale executeCommand callback ignored")
  assert_eq(registers[1], "com.example.Handler#handle")

  local old_def_cb
  local opts_old_def = vim.tbl_extend("force", {}, base, {
    request = function(_, _, cb)
      cb(nil, "com.example.CxPoItemSetBean.setsManual")
    end,
    definition_request = function(_, _, cb)
      old_def_cb = cb
    end,
  })
  copy.copy(opts_old_def)
  copy.copy(vim.tbl_extend("force", {}, base, {
    request = function(_, _, cb)
      cb(nil, "com.example.Handler.handle")
    end,
    definition_request = function() end,
  }))
  assert_eq(#registers, 2)
  assert_eq(registers[2], "com.example.Handler#handle")
  old_def_cb(nil, target_location(target_path, target_src, "setsManual", 1, "utf-16"))
  assert_eq(#registers, 2, "stale definition callback ignored")
  assert_eq(registers[2], "com.example.Handler#handle")
end)

test("copy semantic fallback bounds and raw fallbacks", function()
  local root = test_tmp .. "/copy-bounds"
  local handler_path = root .. "/Handler.java"
  local target_path = root .. "/CxPoItemSetBean.java"
  local other_path = root .. "/Other.java"
  local missing_path = root .. "/Missing.java"
  local handler_src = [[
package com.example;
class Handler {
  void handle() {
    CxPoItemSetBean bean = null;
    bean.setsManual();
  }
}
]]
  local target_src = [[
package com.example;
class CxPoItemSetBean {
  void setsManual() {}
}
]]
  local other_src = "package com.example;\nclass Other {\n  void setsManual() {}\n}\n"
  write_file(handler_path, handler_src)
  write_file(target_path, target_src)
  write_file(other_path, other_src)
  local raw = "com.example.CxPoItemSetBean.setsManual"
  local valid_loc = target_location(target_path, target_src, "setsManual", 1, "utf-16")
  local other_loc = target_location(other_path, other_src, "setsManual", 1, "utf-16")
  local missing_loc = target_location(missing_path, target_src, "setsManual", 1, "utf-16")
  local wrong_range_loc = target_location(target_path, target_src, "CxPoItemSetBean", 1, "utf-16")

  local function run_variant(definition_impl, overrides)
    local ft = fake_timer()
    local def_calls = 0
    local registers, notes = {}, {}
    local opts = {
      client = { offset_encoding = "utf-16" },
      uri = vim.uri_from_fname(handler_path),
      source = handler_src,
      cursor = async_find_cursor(handler_src, "setsManual", 1),
      request = function(_, _, cb)
        cb(nil, raw)
      end,
      definition_request = function(client, position_params, cb)
        def_calls = def_calls + 1
        return definition_impl(client, position_params, cb)
      end,
      schedule = function(fn)
        fn()
      end,
      setreg = function(_, value)
        registers[#registers + 1] = value
      end,
      notify = function(message)
        notes[#notes + 1] = message
      end,
      make_timer = ft.make_timer,
      clear_timer = ft.clear_timer,
    }
    for k, v in pairs(overrides or {}) do
      opts[k] = v
    end
    copy.copy(opts)
    return registers, notes, def_calls
  end

  local function expect_raw(label, definition_impl, overrides)
    local registers, notes, def_calls = run_variant(definition_impl, overrides)
    assert_eq(#registers, 1, label .. ": one write")
    assert_eq(registers[1], raw, label .. ": raw fallback")
    assert_eq(notes[1], "Copied: " .. raw, label .. ": notification")
    return def_calls
  end

  expect_raw("definition error", function(_, _, cb)
    cb({ message = "boom" }, nil)
  end)
  expect_raw("definition nil", function(_, _, cb)
    cb(nil, nil)
  end)
  expect_raw("non-file URI", function(_, _, cb)
    local loc = vim.deepcopy(valid_loc)
    loc.uri = "jdt://contents/Foo.class"
    cb(nil, loc)
  end)
  expect_raw("unreadable target", function(_, _, cb)
    cb(nil, missing_loc)
  end)
  expect_raw("parse-failed target", function(_, _, cb)
    cb(nil, valid_loc)
  end, {
    get_buffer_source = function()
      return nil, "not_found"
    end,
    get_source_info = function()
      return { parse = { ok = false }, lines = coordinates.split_lines(target_src) }
    end,
  })
  expect_raw("range outside declaration", function(_, _, cb)
    cb(nil, wrong_range_loc)
  end)
  expect_raw("invalid range", function(_, _, cb)
    local loc = vim.deepcopy(valid_loc)
    loc.range.start.line = 5
    loc.range["end"].line = 4
    cb(nil, loc)
  end)
  expect_raw("conflicting target types", function(_, _, cb)
    cb(nil, { valid_loc, other_loc })
  end)
  expect_raw("target type mismatch", function(_, _, cb)
    cb(nil, other_loc)
  end)

  local read_calls = 0
  local count_calls = expect_raw("too many targets", function(_, _, cb)
    local many = {}
    for i = 1, copy.MAX_TARGETS + 1 do
      many[i] = valid_loc
    end
    cb(nil, many)
  end, {
    get_buffer_source = function()
      read_calls = read_calls + 1
      return nil, "not_found"
    end,
    get_source_info = function()
      read_calls = read_calls + 1
      return nil, "should not read"
    end,
  })
  assert_eq(count_calls, 1, "definition still requested for valid A fallback")
  assert_eq(read_calls, 0, "target count checked before any source read")

  local huge_path = root .. "/Huge.java"
  write_file(huge_path, string.rep("x", copy.MAX_TARGET_BYTES + 10))
  expect_raw("oversized target file", function(_, _, cb)
    cb(nil, {
      uri = vim.uri_from_fname(huge_path),
      range = {
        start = { line = 0, character = 0 },
        ["end"] = { line = 0, character = 1 },
      },
    })
  end, {
    get_buffer_source = function()
      return nil, "not_found"
    end,
  })

  local anon_src = [[
package com.example;
class Handler {
  void handle() {
    Object o = new Object() { void x() { int anon = 1; } };
  }
}
]]
  local suppressed = expect_raw("local/anonymous suppression", function(_, _, cb)
    cb(nil, valid_loc)
  end, {
    source = anon_src,
    cursor = async_find_cursor(anon_src, "anon = 1", 1),
  })
  assert_eq(suppressed, 0, "definition suppressed for local/anonymous cursor")

  local broken_src = [[
package p;
import q.Helper;
class Host {
  void m() {
    Object o = new Object() {
      void x() {}
]]
  local broken_raw = "q.Helper.x"
  local broken_regs, broken_notes, broken_def = run_variant(function(_, _, cb)
    cb(nil, valid_loc)
  end, {
    source = broken_src,
    cursor = async_find_cursor(broken_src, "void x", 1),
    request = function(_, _, cb)
      cb(nil, broken_raw)
    end,
  })
  assert_eq(broken_regs[1], broken_raw)
  assert_eq(broken_notes[1], "Copied: " .. broken_raw)
  assert_eq(broken_def, 0, "definition suppressed for parse failure")
end)

test("copy semantic fallback caches target parse across agreeing locations", function()
  local root = test_tmp .. "/copy-cache"
  local target_path = root .. "/CxPoItemSetBean.java"
  local target_src = [[
package com.example;
class CxPoItemSetBean {
  void setsManual() {}
  void setsManual(int x) {}
}
]]
  write_file(target_path, target_src)
  local target_parse = parser.parse(target_src)
  local target_lines = coordinates.split_lines(target_src)
  local loc1 = target_location(target_path, target_src, "setsManual", 1, "utf-16")
  local loc2 = target_location(target_path, target_src, "setsManual", 2, "utf-16")
  local loc_links = {
    { targetUri = loc1.uri, targetSelectionRange = loc1.range, targetRange = loc1.range },
    { targetUri = loc2.uri, targetSelectionRange = loc2.range, targetRange = loc2.range },
  }
  local handler_src = [[
package com.example;
class Handler {
  void handle() {
    CxPoItemSetBean bean = null;
    bean.setsManual();
  }
}
]]
  local read_calls = 0
  local seen_max
  local register, notify_msg
  local ft = fake_timer()
  copy.copy({
    client = { offset_encoding = "utf-16" },
    uri = "file:///snapshot/Handler.java",
    source = handler_src,
    cursor = async_find_cursor(handler_src, "setsManual", 1),
    request = function(_, _, cb)
      cb(nil, "com.example.CxPoItemSetBean.setsManual")
    end,
    definition_request = function(_, _, cb)
      cb(nil, loc_links)
    end,
    schedule = function(fn)
      fn()
    end,
    get_buffer_source = function()
      return nil, "not_found"
    end,
    get_source_info = function(path, opts)
      read_calls = read_calls + 1
      seen_max = opts.max_bytes
      return { parse = target_parse, lines = target_lines, filename = path }
    end,
    setreg = function(_, value)
      register = value
    end,
    notify = function(message)
      notify_msg = message
    end,
    make_timer = ft.make_timer,
    clear_timer = ft.clear_timer,
  })
  assert_eq(read_calls, 1, "same canonical target source read/parsed once")
  assert_eq(seen_max, copy.MAX_TARGET_BYTES)
  assert_eq(register, "com.example.CxPoItemSetBean#setsManual")
  assert_eq(notify_msg, "Copied: com.example.CxPoItemSetBean#setsManual")
end)

test("copy prefers modified loaded buffers and rejects oversized buffers", function()
  local real_tmp = vim.uv.fs_realpath("/tmp") or "/tmp"
  local base = vim.fn.fnamemodify(vim.fn.tempname(), ":t")
  local alias_path = "/tmp/" .. base .. ".java"
  local real_path = real_tmp .. "/" .. base .. ".java"
  local stale_src = [[
package com.example;
class CxPoItemSetBean {
  void oldName() {}
}
]]
  local modified_src = [[
package com.example;
class CxPoItemSetBean {
  void setsManual() {}
}
]]
  local handler_src = [[
package com.example;
class Handler {
  void handle() {
    CxPoItemSetBean bean = null;
    bean.setsManual();
  }
}
]]
  write_file(alias_path, stale_src)
  local buf = vim.fn.bufadd(real_path)
  vim.fn.bufload(buf)
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, coordinates.split_lines(modified_src))
  local register
  local ft = fake_timer()
  copy.copy({
    client = { offset_encoding = "utf-16" },
    uri = "file:///snapshot/Handler.java",
    source = handler_src,
    cursor = async_find_cursor(handler_src, "setsManual", 1),
    request = function(_, _, cb)
      cb(nil, "com.example.CxPoItemSetBean.setsManual")
    end,
    definition_request = function(_, _, cb)
      cb(nil, target_location(alias_path, modified_src, "setsManual", 1, "utf-16"))
    end,
    schedule = function(fn)
      fn()
    end,
    get_source_info = function()
      error("loaded buffer must be preferred over disk")
    end,
    setreg = function(_, value)
      register = value
    end,
    notify = function() end,
    make_timer = ft.make_timer,
    clear_timer = ft.clear_timer,
  })
  vim.api.nvim_buf_delete(buf, { force = true })
  assert_eq(register, "com.example.CxPoItemSetBean#setsManual")

  local alias2 = "/tmp/" .. base .. "-large.java"
  local real2 = real_tmp .. "/" .. base .. "-large.java"
  local disk_src = [[
package com.example;
class CxPoItemSetBean {
  void setsManual() {}
}
]]
  write_file(alias2, disk_src)
  local huge_buf = vim.fn.bufadd(real2)
  vim.fn.bufload(huge_buf)
  vim.api.nvim_buf_set_lines(huge_buf, 0, -1, false, { string.rep("x", copy.MAX_TARGET_BYTES + 10) })
  local disk_calls = 0
  local rendered
  copy.copy({
    client = { offset_encoding = "utf-16" },
    uri = "file:///snapshot/Handler.java",
    source = handler_src,
    cursor = async_find_cursor(handler_src, "setsManual", 1),
    request = function(_, _, cb)
      cb(nil, "com.example.CxPoItemSetBean.setsManual")
    end,
    definition_request = function(_, _, cb)
      cb(nil, {
        uri = vim.uri_from_fname(alias2),
        range = {
          start = { line = 0, character = 0 },
          ["end"] = { line = 0, character = 1 },
        },
      })
    end,
    schedule = function(fn)
      fn()
    end,
    get_source_info = function()
      disk_calls = disk_calls + 1
      return { parse = parser.parse(disk_src), lines = coordinates.split_lines(disk_src) }
    end,
    setreg = function(_, value)
      rendered = value
    end,
    notify = function() end,
    make_timer = ft.make_timer,
    clear_timer = ft.clear_timer,
  })
  vim.api.nvim_buf_delete(huge_buf, { force = true })
  assert_eq(rendered, "com.example.CxPoItemSetBean.setsManual", "oversized loaded buffer falls back raw")
  assert_eq(disk_calls, 0, "oversized loaded buffer must not fall back to disk")
end)

test("copy semantic fallback converts positions in the negotiated encoding", function()
  local root = test_tmp .. "/copy-encoding"
  local handler_path = root .. "/Handler.java"
  local target_path = root .. "/CxPoItemSetBean.java"
  local handler_src = [[
package com.example;
class Handler {
  void handle() { String s = "😀"; CxPoItemSetBean bean = null; bean.setsManual(); }
}
]]
  local target_src = [[
package com.example;
class CxPoItemSetBean { String s = "😀"; void setsManual() {} }
]]
  write_file(handler_path, handler_src)
  write_file(target_path, target_src)
  local cursor = async_find_cursor(handler_src, "setsManual", 1)
  local source_line = coordinates.split_lines(handler_src)[cursor.lnum]
  local byte_col = cursor.col
  for _, encoding in ipairs({ "utf-16", "utf-8", "utf-32" }) do
    local expected_char = coordinates.byte_col_to_lsp_col(source_line, byte_col, encoding)
    assert_true(expected_char ~= nil)
    if encoding ~= "utf-8" then
      assert_true(expected_char ~= byte_col, "test line must make encoding differ for " .. encoding)
    end
    local def_params, register
    local ft = fake_timer()
    copy.copy({
      client = { offset_encoding = encoding },
      uri = vim.uri_from_fname(handler_path),
      source = handler_src,
      cursor = cursor,
      request = function(_, _, cb)
        cb(nil, "com.example.CxPoItemSetBean.setsManual")
      end,
      definition_request = function(_, position_params, cb)
        def_params = position_params
        cb(nil, target_location(target_path, target_src, "setsManual", 1, encoding))
      end,
      schedule = function(fn)
        fn()
      end,
      setreg = function(_, value)
        register = value
      end,
      notify = function() end,
      make_timer = ft.make_timer,
      clear_timer = ft.clear_timer,
    })
    assert_eq(def_params.position.line, cursor.lnum - 1)
    assert_eq(def_params.position.character, expected_char, encoding .. " request character")
    assert_eq(register, "com.example.CxPoItemSetBean#setsManual", encoding .. " target range")
  end
end)

-- ---------------------------------------------------------------------------
-- Smart find decisions and Telescope mappings
-- ---------------------------------------------------------------------------

test("smart-find on_prompt_submit resolves all reference forms on <CR>", function()
  assert_eq(telescope.on_prompt_submit("com.dmall.Foo.bar"), {
    action = "resolve",
    input = "com.dmall.Foo.bar",
  })
  assert_eq(telescope.on_prompt_submit("pkg.Type"), {
    action = "resolve",
    input = "pkg.Type",
  })
  assert_eq(telescope.on_prompt_submit("  com.dmall.Foo#bar  "), {
    action = "resolve",
    input = "com.dmall.Foo#bar",
  })
  assert_eq(telescope.on_prompt_submit("com/dmall/Foo.java:23"), {
    action = "resolve",
    input = "com/dmall/Foo.java:23",
  })
  assert_eq(telescope.on_prompt_submit("com/dmall/Foo.java:23:4"), {
    action = "resolve",
    input = "com/dmall/Foo.java:23:4",
  })
  assert_eq(telescope.on_prompt_submit("`pkg.Type#member()`"), {
    action = "resolve",
    input = "pkg.Type#member()",
  })
  assert_eq(telescope.on_prompt_submit("pom.xml"), { action = "select_default" })
  assert_eq(telescope.on_prompt_submit("README.md"), { action = "select_default" })
  assert_eq(telescope.on_prompt_submit("not a reference"), { action = "select_default" })
  assert_eq(telescope.on_prompt_submit("   "), { action = "select_default" })
  assert_eq(telescope.on_prompt_submit(""), { action = "select_default" })
end)

test("smart-find attach_mappings guards, stale prompt, result handling and notifications", function()
  local orig_actions = package.loaded["telescope.actions"]
  local orig_state = package.loaded["telescope.actions.state"]
  local orig_async = resolver.resolve_async
  local orig_jump = actions.jump
  local orig_pick = actions.pick
  local orig_notify = vim.notify

  local actions_log = {}
  local actions_stub = {
    select_default = function(bufnr)
      actions_log[#actions_log + 1] = { "select_default", bufnr }
    end,
    close = function(bufnr)
      actions_log[#actions_log + 1] = { "close", bufnr }
    end,
  }
  local current_line = ""
  local state_stub = {
    get_current_line = function()
      return current_line
    end,
  }
  local notifications = {}
  local async_calls = {}
  local jumps = {}
  local picks = {}

  package.loaded["telescope.actions"] = actions_stub
  package.loaded["telescope.actions.state"] = state_stub
  vim.notify = function(msg)
    notifications[#notifications + 1] = msg
  end
  resolver.resolve_async = function(input, cb, opts)
    async_calls[#async_calls + 1] = { input = input, cb = cb, opts = opts }
    return 1
  end
  actions.jump = function(cand)
    jumps[#jumps + 1] = cand
    return true
  end
  actions.pick = function(cands)
    picks[#picks + 1] = cands
  end

  local ok, err = pcall(function()
    local attach = telescope.attach_mappings()
    local maps = {}
    attach(42, function(modes, key, fn)
      maps[key] = fn
    end)
    assert_true(type(maps["<CR>"]) == "function")
    assert_eq(maps["<C-g>"], nil)

    -- <CR> on non-reference keeps normal file selection
    current_line = "pom.xml"
    maps["<CR>"]()
    assert_eq(#async_calls, 0)
    assert_eq(#actions_log, 1)
    assert_eq(actions_log[1][1], "select_default")

    -- <CR> on dotted FQN starts async resolution; repeated trigger ignored
    actions_log = {}
    current_line = "com.dmall.Foo.bar"
    maps["<CR>"]()
    assert_eq(#async_calls, 1)
    assert_eq(async_calls[1].input, "com.dmall.Foo.bar")
    maps["<CR>"]()
    assert_eq(#async_calls, 1, "resolving guard ignores repeat")
    -- prompt edited before callback -> discard stale result
    current_line = "com.dmall.Foo.other"
    async_calls[1].cb({
      ok = true,
      candidates = { { filename = "/tmp/A.java", lnum = 1, col_byte = 0, col_cp = 1, kind = "method", display = "d" } },
    })
    assert_eq(#jumps, 0)
    assert_eq(#actions_log, 0)

    -- <CR> on # reference starts async resolution
    current_line = "pkg.Type#member"
    maps["<CR>"]()
    assert_eq(#async_calls, 2)
    assert_eq(async_calls[2].input, "pkg.Type#member")

    -- one candidate: close + jump
    local cand = { filename = "/tmp/A.java", lnum = 1, col_byte = 0, col_cp = 1, kind = "method", display = "d" }
    async_calls[2].cb({ ok = true, candidates = { cand } })
    assert_eq(#jumps, 1)
    assert_eq(jumps[1], cand)
    assert_eq(#actions_log, 1)
    assert_eq(actions_log[1][1], "close")

    -- multiple candidates: close + pick
    actions_log = {}
    maps["<CR>"]()
    assert_eq(#async_calls, 3)
    local cands = { cand, { filename = "/tmp/B.java", lnum = 2, col_byte = 0, col_cp = 1, kind = "method", display = "d2" } }
    async_calls[3].cb({ ok = true, candidates = cands })
    assert_eq(#picks, 1)
    assert_eq(#picks[1], 2)
    assert_eq(actions_log[1][1], "close")

    -- zero candidates: notify not found (message distinct)
    notifications = {}
    actions_log = {}
    maps["<CR>"]()
    assert_eq(#async_calls, 4)
    async_calls[4].cb({ ok = false, kind = "not_found", err = "No Java reference found" })
    assert_eq(actions_log[1][1], "close")
    assert_match(notifications[#notifications], "No Java reference found")

    -- parse error: distinct notification
    notifications = {}
    maps["<CR>"]()
    assert_eq(#async_calls, 5)
    async_calls[5].cb({
      ok = false,
      kind = "parse_error",
      err = "Candidate files could not be parsed (1 failed)",
      parse_failures = 1,
    })
    assert_match(notifications[#notifications], "could not be parsed")

    -- A pending fallback whose token was invalidated by a newer generation
    -- (live filtering/cancellation) must not keep the submit guard latched.
    async_calls = {}
    actions_log = {}
    current_line = "pkg.Stuck#first"
    maps["<CR>"]()
    assert_eq(#async_calls, 1)
    resolver.new_generation()
    current_line = "pkg.Stuck#second"
    maps["<CR>"]()
    assert_eq(#async_calls, 2, "invalidated pending request must not block <CR>")
    assert_eq(async_calls[2].input, "pkg.Stuck#second")
    maps["<CR>"]()
    assert_eq(#async_calls, 2, "current pending request still guards repeat")
    -- A late callback from the old request cannot clear the new request guard.
    async_calls[1].cb({
      ok = true,
      candidates = { { filename = "/tmp/Stale.java", lnum = 1, col_byte = 0, col_cp = 1, kind = "method", display = "d" } },
    })
    maps["<CR>"]()
    assert_eq(#async_calls, 2)
    -- Returning to the same reference after invalidation can also restart it.
    current_line = "pkg.Same#x"
    maps["<CR>"]()
    assert_eq(#async_calls, 3)
    resolver.new_generation()
    maps["<CR>"]()
    assert_eq(#async_calls, 4)

    -- non-reference input keeps normal file selection
    async_calls = {}
    actions_log = {}
    current_line = "not a reference"
    maps["<CR>"]()
    assert_eq(#async_calls, 0)
    assert_eq(#actions_log, 1)
    assert_eq(actions_log[1][1], "select_default")
  end)

  package.loaded["telescope.actions"] = orig_actions
  package.loaded["telescope.actions.state"] = orig_state
  resolver.resolve_async = orig_async
  actions.jump = orig_jump
  actions.pick = orig_pick
  vim.notify = orig_notify
  if not ok then
    error(err)
  end
end)


test("live Java finder delegates normal prompts and emits candidate entries", function()
  local orig_resolve = resolver.resolve_async
  local resolve_calls = {}
  resolver.resolve_async = function(input, cb, opts)
    resolve_calls[#resolve_calls + 1] = { input = input, cb = cb, token = opts and opts.token }
    return opts and opts.token
  end
  local ok, err = pcall(function()
    local inner_calls = {}
    local inner_closed = 0
    local inner = setmetatable({
      close = function()
        inner_closed = inner_closed + 1
      end,
    }, {
      __call = function(_, prompt, process_result, process_complete)
        inner_calls[#inner_calls + 1] = prompt
        process_result({ display = "file:" .. prompt, ordinal = "file:" .. prompt })
        process_complete()
      end,
    })
    local current_prompt = ""
    local finder = telescope.wrap_finder(inner, {
      debounce = 0,
      get_prompt = function()
        return current_prompt
      end,
    })
    assert_true(finder._java_reference_finder)
    local entries, completes = {}, 0
    local function collect(entry)
      entries[#entries + 1] = entry
    end
    local function done()
      completes = completes + 1
    end

    current_prompt = "pom.xml"
    finder(current_prompt, collect, done)
    assert_eq(inner_calls, { "pom.xml" })
    assert_eq(#entries, 1)
    assert_eq(entries[1].display, "file:pom.xml")
    assert_eq(completes, 1)
    assert_eq(#resolve_calls, 0)

    entries, completes = {}, 0
    current_prompt = "  com.dmall.Foo#bar()  "
    finder(current_prompt, collect, done)
    assert_eq(#resolve_calls, 1)
    assert_eq(resolve_calls[1].input, "com.dmall.Foo#bar()")
    assert_eq(#entries, 0)
    assert_eq(completes, 0, "completion waits for live resolution")
    local c1 = {
      filename = "/tmp/A.java",
      lnum = 10,
      col_byte = 4,
      col_cp = 5,
      kind = "method",
      display = "/tmp/A.java:10:5 [method]",
    }
    local c2 = {
      filename = "/tmp/B.java",
      lnum = 2,
      col_byte = 0,
      col_cp = 1,
      kind = "method",
      display = "/tmp/B.java:2:1 [method]",
    }
    resolve_calls[1].cb({ ok = true, candidates = { c1, c2 } })
    assert_eq(#entries, 2)
    assert_eq(entries[1].value, c1)
    assert_eq(entries[1].display, c1.display)
    assert_eq(entries[1].ordinal, current_prompt)
    assert_eq(entries[1]._java_ref, "com.dmall.Foo#bar()")
    assert_eq(entries[1].filename, c1.filename)
    assert_eq(entries[1].path, c1.filename)
    assert_eq(entries[1].lnum, c1.lnum)
    assert_eq(entries[1].col, c1.col_cp)
    assert_eq(entries[1].colend, c1.col_cp + 1)
    assert_eq(entries[1].index, 1)
    assert_true(entries[1].valid)
    assert_eq(entries[2].index, 2)
    assert_eq(completes, 1)

    -- Multi-byte prefix: Telescope entries carry 1-based byte columns, not
    -- codepoint columns, so preview highlights the declaration start.
    local wide = telescope.candidate_entry({
      filename = "/tmp/W.java",
      lnum = 3,
      col_byte = 10,
      col_cp = 7,
      display = "/tmp/W.java:3:7 [method]",
    }, "pkg.Wide#m", "pkg.Wide#m", 1)
    assert_eq(wide.col, 11)
    assert_eq(wide.colend, 12)

    -- A failed/empty live resolution completes with no rows and no typing notification.
    entries, completes = {}, 0
    current_prompt = "pkg.Missing#m"
    finder(current_prompt, collect, done)
    assert_eq(#resolve_calls, 2)
    resolve_calls[2].cb({ ok = false, kind = "not_found" })
    assert_eq(#entries, 0)
    assert_eq(completes, 1)

    finder:close()
    assert_eq(inner_closed, 1)
  end)
  resolver.resolve_async = orig_resolve
  if not ok then
    error(err)
  end
end)

test("live Java finder debounces, cancels stale timers and ignores stale callbacks", function()
  local orig_resolve = resolver.resolve_async
  local resolve_calls = {}
  resolver.resolve_async = function(input, cb, opts)
    resolve_calls[#resolve_calls + 1] = { input = input, cb = cb, token = opts and opts.token }
    return opts and opts.token
  end
  local ok, err = pcall(function()
    local inner_calls = 0
    local inner = setmetatable({
      close = function() end,
    }, {
      __call = function(_, prompt, process_result, process_complete)
        inner_calls = inner_calls + 1
        process_result({ display = "file:" .. prompt, ordinal = prompt })
        process_complete()
      end,
    })
    local scheduled = {}
    local current_prompt = ""
    local finder = telescope.wrap_finder(inner, {
      debounce = 50,
      get_prompt = function()
        return current_prompt
      end,
      defer = function(fn, ms)
        local handle = { stopped = false, closed = false, ms = ms, fn = fn }
        function handle:stop()
          self.stopped = true
        end
        function handle:close()
          self.closed = true
        end
        scheduled[#scheduled + 1] = handle
        return handle
      end,
    })
    local entries, completes = {}, 0
    local function collect(entry)
      entries[#entries + 1] = entry
    end
    local function done()
      completes = completes + 1
    end

    current_prompt = "pkg.A#first"
    finder(current_prompt, collect, done)
    assert_eq(#scheduled, 1)
    assert_eq(scheduled[1].ms, 50)
    assert_eq(#resolve_calls, 0, "resolution waits for the debounce timer")

    current_prompt = "pkg.B#second"
    finder(current_prompt, collect, done)
    assert_eq(#scheduled, 2)
    assert_true(scheduled[1].stopped, "new prompt cancels previous timer")
    assert_true(scheduled[1].closed)
    scheduled[2].fn()
    assert_eq(#resolve_calls, 1)
    assert_eq(resolve_calls[1].input, "pkg.B#second")

    -- Prompt changed without a new finder call yet: mismatch callback is ignored.
    current_prompt = "pkg.B#changed"
    resolve_calls[1].cb({ ok = true, candidates = { { filename = "/tmp/Stale.java", lnum = 1, col_cp = 1 } } })
    assert_eq(#entries, 0)
    assert_eq(completes, 0)

    -- A fresh finder call resolves again and emits the new candidate.
    entries, completes = {}, 0
    current_prompt = "pkg.C#third"
    finder(current_prompt, collect, done)
    assert_eq(#scheduled, 3)
    scheduled[3].fn()
    assert_eq(#resolve_calls, 2)
    local cand = { filename = "/tmp/C.java", lnum = 3, col_cp = 7, display = "/tmp/C.java:3:7 [method]" }
    resolve_calls[2].cb({ ok = true, candidates = { cand } })
    assert_eq(#entries, 1)
    assert_eq(entries[1].value, cand)
    assert_eq(completes, 1)

    -- Switching to a normal file query cancels a pending live resolution.
    entries, completes = {}, 0
    current_prompt = "pkg.D#fourth"
    finder(current_prompt, collect, done)
    assert_eq(#scheduled, 4)
    scheduled[4].fn()
    assert_eq(#resolve_calls, 3)
    current_prompt = "pom.xml"
    finder(current_prompt, collect, done)
    assert_eq(inner_calls, 1)
    assert_false(resolver.is_current(resolve_calls[3].token), "pending live token invalidated")
    entries, completes = {}, 0
    resolve_calls[3].cb({ ok = true, candidates = { { filename = "/tmp/D.java", lnum = 1, col_cp = 1 } } })
    assert_eq(#entries, 0)
    assert_eq(completes, 0)
  end)
  resolver.resolve_async = orig_resolve
  if not ok then
    error(err)
  end
end)

test("attach_mappings wraps picker finder live and <CR> jumps selected live candidate", function()
  local orig_state = package.loaded["telescope.actions.state"]
  local orig_actions = package.loaded["telescope.actions"]
  local orig_resolve = resolver.resolve_async
  local orig_jump = actions.jump
  local orig_notify = vim.notify

  local actions_log = {}
  local actions_stub = {
    close = function(bufnr)
      actions_log[#actions_log + 1] = { "close", bufnr }
    end,
    select_default = function(bufnr)
      actions_log[#actions_log + 1] = { "select_default", bufnr }
    end,
  }
  local current_line = ""
  local selected_entry = nil
  local inner = setmetatable({
    close = function() end,
  }, {
    __call = function(_, prompt, process_result, process_complete)
      process_complete()
    end,
  })
  local picker = {
    finder = inner,
    _get_prompt = function()
      return current_line
    end,
  }
  local state_stub = {
    get_current_line = function()
      return current_line
    end,
    get_current_picker = function()
      return picker
    end,
    get_selected_entry = function()
      return selected_entry
    end,
  }
  local jumps = {}
  local async_calls = {}
  package.loaded["telescope.actions"] = actions_stub
  package.loaded["telescope.actions.state"] = state_stub
  resolver.resolve_async = function(input, cb, opts)
    async_calls[#async_calls + 1] = { input = input, cb = cb, opts = opts }
    return opts and opts.token
  end
  actions.jump = function(cand)
    jumps[#jumps + 1] = cand
    return true
  end
  vim.notify = function() end

  local ok, err = pcall(function()
    local maps = {}
    local attach = telescope.attach_mappings()
    attach(77, function(_, key, fn)
      maps[key] = fn
    end)
    assert_true(type(picker.finder) == "table" and picker.finder._java_reference_finder)
    assert_eq(picker.finder.inner, inner)

    local cand = {
      filename = "/tmp/Live.java",
      lnum = 4,
      col_byte = 0,
      col_cp = 1,
      kind = "method",
      display = "/tmp/Live.java:4:1 [method]",
    }
    current_line = "pkg.Type#live"
    selected_entry = { value = cand, _java_ref = "pkg.Type#live" }
    maps["<CR>"]()
    assert_eq(#async_calls, 0, "selected live candidate does not trigger fallback resolution")
    assert_eq(#jumps, 1)
    assert_eq(jumps[1], cand)
    assert_eq(actions_log[1][1], "close")

    -- Selection belonging to a different prompt cannot be jumped.
    actions_log, jumps = {}, {}
    selected_entry = { value = cand, _java_ref = "pkg.Other#live" }
    maps["<CR>"]()
    assert_eq(#async_calls, 1)
    assert_eq(async_calls[1].input, "pkg.Type#live")
    assert_eq(#jumps, 0)

    current_line = "pom.xml"
    selected_entry = nil
    actions_log = {}
    maps["<CR>"]()
    assert_eq(#async_calls, 1)
    assert_eq(actions_log[1][1], "select_default")
  end)

  package.loaded["telescope.actions"] = orig_actions
  package.loaded["telescope.actions.state"] = orig_state
  resolver.resolve_async = orig_resolve
  actions.jump = orig_jump
  vim.notify = orig_notify
  if not ok then
    error(err)
  end
end)

vim.fn.delete(test_tmp, "rf")
print(string.format("%d passed, %d failed", passed, failed))
if failed > 0 then
  os.exit(1)
end
