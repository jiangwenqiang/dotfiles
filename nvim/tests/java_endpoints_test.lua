#!/usr/bin/env nvim -l
-- Headless tests for Java controller endpoint extraction, indexing and picker.
-- Run from the repository root:
--   nvim --headless -u NONE -l nvim/tests/java_endpoints_test.lua

local script = debug.getinfo(1, "S").source:sub(2)
local test_dir = vim.fn.fnamemodify(script, ":p:h")
local nvim_root = vim.fn.fnamemodify(test_dir, ":h")
package.path = nvim_root .. "/lua/?.lua;" .. nvim_root .. "/lua/?/init.lua;" .. package.path

local parser = require("core.java.parser")
local sources = require("core.java.sources")
local coordinates = require("core.java.coordinates")
local java_endpoint = require("core.java.endpoint")

local passed, failed = 0, 0
local failures = {}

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
    failures[#failures + 1] = name
    print("FAIL - " .. name .. ": " .. tostring(err))
  end
end

local function write_file(path, content)
  vim.fn.mkdir(vim.fn.fnamemodify(path, ":h"), "p")
  local f = assert(io.open(path, "w"))
  f:write(content)
  f:close()
end

local tmp = vim.fn.tempname()
vim.fn.mkdir(tmp, "p")

-- ---------------------------------------------------------------------------
-- Task 1: parser annotation capture and source root helper
-- ---------------------------------------------------------------------------

test("parser captures qualified type and method annotations with token ranges", function()
  local src = table.concat({
    "package com.example;",
    "@org.springframework.web.bind.annotation.RestController",
    "@RequestMapping(value = \"/api\")",
    "public class C {",
    "  @GetMapping(path = \"/list\")",
    "  public void list() {}",
    "}",
  }, "\n")
  local res = parser.parse(src)
  assert_true(res.ok, res.err)
  assert_eq(#res.types, 1)
  local node = res.types[1]
  assert_eq(#node.annotations, 2, "type annotations")
  local rest = node.annotations[1]
  assert_eq(rest.name, "RestController")
  assert_eq(rest.qualified_name, "org.springframework.web.bind.annotation.RestController")
  assert_eq(res.tokens[rest.start_tok].text, "@")
  assert_eq(rest.args_from, nil)
  assert_eq(rest.args_to, nil)
  local mapping = node.annotations[2]
  assert_eq(mapping.name, "RequestMapping")
  assert_eq(mapping.qualified_name, "RequestMapping")
  assert_eq(res.tokens[mapping.args_from].text, "(")
  assert_eq(res.tokens[mapping.args_to].text, ")")
  assert_eq(res.tokens[mapping.end_tok].text, ")")

  assert_eq(#node.methods, 1)
  local method = node.methods[1]
  assert_eq(method.name, "list")
  assert_eq(#method.annotations, 1)
  local get = method.annotations[1]
  assert_eq(get.name, "GetMapping")
  assert_eq(get.qualified_name, "GetMapping")
  assert_eq(res.tokens[get.start_tok].text, "@")
  assert_eq(res.tokens[get.args_from].text, "(")
  assert_eq(res.tokens[get.args_to].text, ")")
  assert_true(method.name_tok ~= nil)
end)

test("parser captures annotations interleaved with modifiers and nested types", function()
  local src = table.concat({
    "public @A static @B final class Outer {",
    "  @C public @D static class Inner {",
    "    @E @F void m() {}",
    "  }",
    "}",
  }, "\n")
  local res = parser.parse(src)
  assert_true(res.ok, res.err)
  local outer = res.types[1]
  local outer_names = {}
  for _, a in ipairs(outer.annotations) do
    outer_names[#outer_names + 1] = a.name
  end
  assert_eq(table.concat(outer_names, ","), "A,B")
  assert_eq(#outer.children, 1)
  local inner = outer.children[1]
  local inner_names = {}
  for _, a in ipairs(inner.annotations) do
    inner_names[#inner_names + 1] = a.name
  end
  assert_eq(table.concat(inner_names, ","), "C,D")
  assert_eq(#inner.methods, 1)
  local m_names = {}
  for _, a in ipairs(inner.methods[1].annotations) do
    m_names[#m_names + 1] = a.name
  end
  assert_eq(table.concat(m_names, ","), "E,F")
end)

test("sources.get_root_for_path climbs to highest project marker", function()
  local root = tmp .. "/root_helper/svc"
  write_file(root .. "/pom.xml", "<project/>\n")
  write_file(root .. "/module/src/Main.java", "class Main {}\n")
  assert_eq(sources.get_root_for_path(root .. "/module/src/Main.java"), root)
end)

-- ---------------------------------------------------------------------------
-- Task 2: pure endpoint extraction
-- ---------------------------------------------------------------------------

local function endpoint_pairs(list)
  local out = {}
  for _, r in ipairs(list) do
    out[#out + 1] = r.method .. " " .. r.path
  end
  return out
end

local function find_endpoint(list, method, path)
  for _, r in ipairs(list) do
    if r.method == method and r.path == path then
      return r
    end
  end
  return nil
end

test("extracts basic mappings, path attributes, arrays and display fields", function()
  local src = table.concat({
    "package com.example;",
    "@RestController",
    "@RequestMapping(\"/api\")",
    "public class UserController {",
    "  @GetMapping(\"/list\") public void list() {}",
    "  @PostMapping(value = \"/create\") public void create() {}",
    "  @PutMapping(path = \"update\") public void update() {}",
    "  @DeleteMapping({\"/delete\", \"/remove\"}) public void delete() {}",
    "}",
  }, "\n")
  local list = java_endpoint.parse_source(src, "/repo/svc/src/UserController.java", "/repo/svc")
  assert_eq(endpoint_pairs(list), {
    "POST /api/create",
    "DELETE /api/delete",
    "GET /api/list",
    "DELETE /api/remove",
    "PUT /api/update",
  })
  local r = find_endpoint(list, "GET", "/api/list")
  assert_true(r ~= nil)
  assert_eq(r.class_name, "UserController")
  assert_eq(r.method_name, "list")
  assert_eq(r.filename, "/repo/svc/src/UserController.java")
  assert_eq(r.lnum, 5)
  local method_line = src:match("  @GetMapping[^\n]+")
  assert_eq(r.col_byte, method_line:find("list()", 1, true) - 1)
  assert_eq(r.display, "GET  /api/list  UserController#list  src/UserController.java")
  assert_match(r.ordinal, "GET")
  assert_match(r.ordinal, "/api/list")
  assert_match(r.ordinal, "UserController")
  assert_match(r.ordinal, "list")
  assert_match(r.ordinal, "src/UserController%.java")
end)

test("supports literal concat, same-file constants, shadowing and partial arrays", function()
  local src = table.concat({
    "class Outer {",
    "  static final String OUTER = \"/outer\";",
    "  @RestController",
    "  static class Inner {",
    "    static final String PATH = \"/inner\";",
    "    static final String BASE = \"https://ignored\";",
    "    @GetMapping({ PATH, PATH + \"/sub\", UNKNOWN, \"/x\" + UNKNOWN })",
    "    void m() {}",
    "    @GetMapping(OUTER)",
    "    void o() {}",
    "  }",
    "}",
  }, "\n")
  local list = java_endpoint.parse_source(src, "/svc/Inner.java", "/svc")
  assert_eq(endpoint_pairs(list), {
    "GET /inner",
    "GET /inner/sub",
    "GET /outer",
  })
end)

test("resolves qualified same-file constants and skips ambiguous/unknown ones", function()
  local src = table.concat({
    "class A { static class Constants { static final String PATH = \"/a\"; } }",
    "class B { static class Constants { static final String PATH = \"/b\"; } }",
    "@RestController",
    "class C {",
    "  @GetMapping(A.Constants.PATH)",
    "  void a() {}",
    "  @GetMapping(Constants.PATH)",
    "  void ambiguous() {}",
    "  @GetMapping(NoSuch.PATH)",
    "  void unknown() {}",
    "  @GetMapping(\"/ok\")",
    "  void ok() {}",
    "}",
  }, "\n")
  local list = java_endpoint.parse_source(src, "/svc/C.java", "/svc")
  assert_eq(endpoint_pairs(list), {
    "GET /a",
    "GET /ok",
  })
end)

test("HTTP method union, class-level methods, ANY and duplicate collapse", function()
  local src = table.concat({
    "@RestController",
    "@RequestMapping(value = \"/run\", method = RequestMethod.POST)",
    "class Run {",
    "  @GetMapping(\"/get\") void get() {}",
    "  @RequestMapping(\"/bare\") void bare() {}",
    "  @PostMapping(\"/post\") void post() {}",
    "  @RequestMapping(\"/dup\") void dup() {}",
    "}",
    "@RestController",
    "@RequestMapping(value = \"/multi\", method = { RequestMethod.POST, RequestMethod.GET })",
    "class Multi {",
    "  @RequestMapping(\"/bare\") void bare() {}",
    "  @PutMapping(\"/put\") void put() {}",
    "}",
    "@RestController",
    "class AnyCtl {",
    "  @RequestMapping(\"/any\") void anyMethod() {}",
    "}",
  }, "\n")
  local list = java_endpoint.parse_source(src, "/svc/Methods.java", "/svc")
  assert_eq(endpoint_pairs(list), {
    "ANY /any",
    "GET /multi/bare",
    "POST /multi/bare",
    "GET /multi/put",
    "POST /multi/put",
    "PUT /multi/put",
    "POST /run/bare",
    "POST /run/dup",
    "GET /run/get",
    "POST /run/get",
    "POST /run/post",
  })
  local any = find_endpoint(list, "ANY", "/any")
  assert_true(any ~= nil)
  assert_match(any.ordinal, "GET")
  assert_match(any.ordinal, "POST")
  assert_eq(#list, 11)
end)

test("supports parenthesized path literals, concatenations and constants", function()
  local src = table.concat({
    "@RestController",
    "class Parenthesized {",
    "  static final String BASE = \"/base\";",
    "  @GetMapping((\"/paren\"))",
    "  void a() {}",
    "  @GetMapping((\"/x\" + \"/y\"))",
    "  void b() {}",
    "  @GetMapping(((BASE + \"/sub\")))",
    "  void c() {}",
    "  @GetMapping((BASE))",
    "  void d() {}",
    "}",
  }, "\n")
  local list = java_endpoint.parse_source(src, "/svc/Parenthesized.java", "/svc")
  assert_eq(endpoint_pairs(list), {
    "GET /base",
    "GET /base/sub",
    "GET /paren",
    "GET /x/y",
  })
end)

test("supports parenthesized HTTP method expressions and array items", function()
  local src = table.concat({
    "@RestController",
    "class MethodParens {",
    "  @RequestMapping(path = \"/scalar\", method = (RequestMethod.GET))",
    "  void scalar() {}",
    "  @RequestMapping(path = \"/array\", method = { ((RequestMethod.POST)), RequestMethod.PUT })",
    "  void array() {}",
    "}",
  }, "\n")
  local list = java_endpoint.parse_source(src, "/svc/MethodParens.java", "/svc")
  assert_eq(endpoint_pairs(list), {
    "POST /array",
    "PUT /array",
    "GET /scalar",
  })
end)

test("supports multiple string constants in one field declaration", function()
  local src = table.concat({
    "@RestController",
    "class MultiConstants {",
    "  static final String A = \"/a\", B = \"/b\", C = A + \"/c\";",
    "  static final String X = \"/x\", Y;",
    "  @GetMapping(A) void a() {}",
    "  @GetMapping(B) void b() {}",
    "  @GetMapping(C) void c() {}",
    "  @GetMapping(X) void x() {}",
    "  @GetMapping(Y) void y() {}",
    "}",
  }, "\n")
  local list = java_endpoint.parse_source(src, "/svc/MultiConstants.java", "/svc")
  assert_eq(endpoint_pairs(list), {
    "GET /a",
    "GET /a/c",
    "GET /b",
    "GET /x",
  })
end)

test("ignores comments, strings, non-controllers and handles qualified annotations", function()
  local src = table.concat({
    "class NotCtl { @GetMapping(\"/no\") void m() {} }",
    "@RestControllerAdvice",
    "class Advice { @GetMapping(\"/advice\") void m() {} }",
    "@org.springframework.web.bind.annotation.RestController",
    "@org.springframework.web.bind.annotation.RequestMapping(value = \"/q\")",
    "class Qualified {",
    "  // @GetMapping(\"/fake\")",
    "  String s = \"@PostMapping(\\\"/fake\\\")\";",
    "  @org.springframework.web.bind.annotation.GetMapping(",
    "    \"/real\"",
    "  )",
    "  void real() {}",
    "}",
  }, "\n")
  local list = java_endpoint.parse_source(src, "/svc/Qualified.java", "/svc")
  assert_eq(endpoint_pairs(list), { "GET /q/real" })
end)

test("reports separate col_byte and col_cp for multi-byte prefixes", function()
  local line = "  @GetMapping(\"/路径\") public void list() {}"
  local src = "@RestController\nclass C {\n" .. line .. "\n}\n"
  local list = java_endpoint.parse_source(src, "/svc/C.java", "/svc")
  assert_eq(#list, 1)
  local r = list[1]
  assert_eq(r.method, "GET")
  assert_eq(r.path, "/路径")
  local expected_byte = assert(line:find("list", 1, true)) - 1
  assert_eq(r.col_byte, expected_byte)
  assert_eq(r.col_cp, vim.fn.strchars(line:sub(1, expected_byte)) + 1)
  assert_true(r.col_byte > r.col_cp - 1, "multi-byte prefix must make byte col differ from cp col")
  assert_eq(r.lnum, 3)
end)

-- ---------------------------------------------------------------------------
-- Task 3: scope, discovery, cache and async
-- ---------------------------------------------------------------------------

local function real_read(path)
  local f = io.open(path, "rb")
  if not f then
    return nil
  end
  local data = f:read("*a")
  f:close()
  return data
end

local function file_exists(path)
  local f = io.open(path, "rb")
  if f then
    f:close()
    return true
  end
  return false
end

test("get_roots scopes to current buffer's single service root", function()
  local base = tmp .. "/scope"
  local mono = base
  local svc = mono .. "/svc"
  local other = mono .. "/other"
  write_file(svc .. "/pom.xml", "<project/>\n")
  write_file(svc .. "/module/src/A.java", "class A {}\n")
  write_file(other .. "/pom.xml", "<project/>\n")
  local runtime = {
    buffer_name = function()
      return svc .. "/module/src/A.java"
    end,
    cwd = function()
      return mono
    end,
    jdtls_roots = function()
      return { other, svc }
    end,
    stat = function(path)
      return vim.uv.fs_stat(path)
    end,
  }
  assert_eq(java_endpoint.get_roots({ runtime = runtime }), { svc })
  assert_eq(java_endpoint.get_roots({ root = svc, runtime = runtime }), { svc })
  assert_eq(java_endpoint.get_roots({ root = "/explicit/root", runtime = runtime }), { "/explicit/root" })
end)

test("get_roots falls back to sources.get_roots for unnamed buffer", function()
  local base = tmp .. "/scope_fallback"
  local cwd = base .. "/cwd"
  local svc1 = base .. "/svc1"
  local svc2 = base .. "/svc2"
  write_file(cwd .. "/README.md", "x\n")
  write_file(svc1 .. "/pom.xml", "<project/>\n")
  write_file(svc2 .. "/pom.xml", "<project/>\n")
  local runtime = {
    buffer_name = function()
      return ""
    end,
    cwd = function()
      return cwd
    end,
    jdtls_roots = function()
      return { svc1, svc2 }
    end,
    stat = function(path)
      return vim.uv.fs_stat(path)
    end,
  }
  local got = java_endpoint.get_roots({ runtime = runtime })
  local set = {}
  for _, r in ipairs(got) do
    set[r] = true
  end
  assert_true(set[cwd], "cwd root present")
  assert_true(set[svc1], "svc1 root present")
  assert_true(set[svc2], "svc2 root present")
end)

local function make_async_root(name)
  local root = tmp .. "/async/" .. name
  write_file(root .. "/pom.xml", "<project/>\n")
  return root
end

local function wait_find(root, runtime, opts, extra)
  opts = opts or {}
  local o = {
    root = root,
    runtime = runtime,
  }
  for k, v in pairs(opts) do
    o[k] = v
  end
  if extra then
    for k, v in pairs(extra) do
      o[k] = v
    end
  end
  local result, result_err
  java_endpoint.find_async(o, function(entries, err)
    result = entries
    result_err = err
  end)
  return result, result_err
end

test("real rg discovery finds qualified controller and excludes advice", function()
  local root = make_async_root("rg_qualified")
  write_file(
    root .. "/src/Q.java",
    "@org.springframework.web.bind.annotation.RestController\nclass Q { @GetMapping(\"/q\") void q() {} }\n"
  )
  write_file(root .. "/src/Advice.java", "@RestControllerAdvice\nclass Advice { @GetMapping(\"/bad\") void b() {} }\n")
  local cache_dir = tmp .. "/cache_rg"
  local rg_seen = nil
  local runtime = {
    buffer_name = function()
      return root .. "/src/Q.java"
    end,
    cwd = function()
      return root
    end,
    jdtls_roots = function()
      return {}
    end,
    stat = function(path)
      return vim.uv.fs_stat(path)
    end,
    read_file = real_read,
    schedule = function(fn)
      fn()
    end,
    cache_dir = function()
      return cache_dir
    end,
    hash = function()
      return "rg_root"
    end,
    notify = function() end,
    make_timer = function()
      return {}
    end,
    clear_timer = function() end,
    run = function(cmd, opts, cb)
      for _, v in ipairs(cmd) do
        if v == java_endpoint.CONTROLLER_PATTERN then
          rg_seen = v
        end
      end
      local res = vim.system(cmd, opts):wait()
      cb(res)
    end,
  }
  java_endpoint.reset()
  local entries, err = wait_find(root, runtime)
  assert_eq(err, nil)
  assert_eq(rg_seen, java_endpoint.CONTROLLER_PATTERN)
  assert_eq(endpoint_pairs(entries), { "GET /q" })
end)

test("async cache flow handles warm hits, changes, removed mappings/files and disk reload", function()
  local root = make_async_root("cache_flow")
  local cache_dir = tmp .. "/cache_flow"
  local a_path = root .. "/src/A.java"
  local b_path = root .. "/src/B.java"
  local c_path = root .. "/src/C.java"
  write_file(a_path, "@RestController\nclass A { @GetMapping(\"/a\") void a() {} }\n")
  write_file(b_path, "@RestController\nclass B { @GetMapping(\"/b\") void b() {} }\n")
  local listed = { "src/A.java", "src/B.java" }
  local reads = {}
  local run_calls = 0
  local runtime = {
    buffer_name = function()
      return a_path
    end,
    cwd = function()
      return root
    end,
    jdtls_roots = function()
      return {}
    end,
    stat = function(path)
      return vim.uv.fs_stat(path)
    end,
    read_file = function(path)
      reads[path] = (reads[path] or 0) + 1
      return real_read(path)
    end,
    schedule = function(fn)
      fn()
    end,
    cache_dir = function()
      return cache_dir
    end,
    hash = function()
      return "flow_root"
    end,
    notify = function() end,
    make_timer = function()
      return {}
    end,
    clear_timer = function() end,
    run = function(_, _, cb)
      run_calls = run_calls + 1
      cb({ code = 0, signal = 0, stdout = table.concat(listed, "\n") .. "\n", stderr = "" })
    end,
  }
  java_endpoint.reset()
  local entries = wait_find(root, runtime)
  assert_eq(endpoint_pairs(entries), { "GET /a", "GET /b" })
  assert_eq(reads[a_path], 1)
  assert_eq(reads[b_path], 1)
  assert_eq(run_calls, 1)
  assert_true(file_exists(cache_dir .. "/flow_root.json"), "disk cache written")

  -- warm hit: no reads
  entries = wait_find(root, runtime)
  assert_eq(endpoint_pairs(entries), { "GET /a", "GET /b" })
  assert_eq(reads[a_path], 1)
  assert_eq(reads[b_path], 1)
  assert_eq(run_calls, 2)

  -- change A only; size changes as well as content
  write_file(a_path, "@RestController\nclass A { @GetMapping(\"/a2\") void a() {} }\n")
  entries = wait_find(root, runtime)
  assert_eq(endpoint_pairs(entries), { "GET /a2", "GET /b" })
  assert_eq(reads[a_path], 2)
  assert_eq(reads[b_path], 1)

  -- A loses its mapping annotation but stays @RestController
  write_file(a_path, "@RestController\nclass A { void a() {} }\n")
  entries = wait_find(root, runtime)
  assert_eq(endpoint_pairs(entries), { "GET /b" })
  assert_eq(reads[a_path], 3)
  -- cached empty list for unchanged no-mapping file
  entries = wait_find(root, runtime)
  assert_eq(endpoint_pairs(entries), { "GET /b" })
  assert_eq(reads[a_path], 3)

  -- add C, remove B
  write_file(c_path, "@RestController\nclass C { @GetMapping(\"/c\") void c() {} }\n")
  listed = { "src/A.java", "src/C.java" }
  entries = wait_find(root, runtime)
  assert_eq(endpoint_pairs(entries), { "GET /c" })
  assert_eq(reads[c_path], 1)

  -- disk reload after memory reset skips unchanged files
  java_endpoint.reset()
  local reads_before_reset = {}
  for k, v in pairs(reads) do
    reads_before_reset[k] = v
  end
  entries = wait_find(root, runtime)
  assert_eq(endpoint_pairs(entries), { "GET /c" })
  for k, v in pairs(reads_before_reset) do
    assert_eq(reads[k], v, "no re-read after disk reload: " .. k)
  end

  -- malformed disk cache is ignored and rebuilt
  write_file(cache_dir .. "/flow_root.json", "{not json")
  java_endpoint.reset()
  reads = {}
  entries = wait_find(root, runtime)
  assert_eq(endpoint_pairs(entries), { "GET /c" })
  assert_true((reads[a_path] or 0) >= 1, "A re-read after malformed cache")
  assert_true((reads[c_path] or 0) >= 1, "C re-read after malformed cache")

  -- wrong cache version is ignored
  write_file(cache_dir .. "/flow_root.json", '{"version":999,"files":{}}')
  java_endpoint.reset()
  reads = {}
  entries = wait_find(root, runtime)
  assert_eq(endpoint_pairs(entries), { "GET /c" })
  assert_true((reads[c_path] or 0) >= 1, "C re-read after version mismatch")
end)

test("read failure preserves cache, returns error and retries on next scan", function()
  local root = make_async_root("read_fail")
  local path = root .. "/src/A.java"
  write_file(path, "@RestController\nclass A { @GetMapping(\"/a\") void a() {} }\n")
  local cache_dir = tmp .. "/cache_read_fail"
  local fail_read = false
  local reads = 0
  local runtime = {
    buffer_name = function()
      return path
    end,
    cwd = function()
      return root
    end,
    jdtls_roots = function()
      return {}
    end,
    stat = function(p)
      return vim.uv.fs_stat(p)
    end,
    read_file = function(p)
      if fail_read then
        return nil
      end
      reads = reads + 1
      return real_read(p)
    end,
    schedule = function(fn)
      fn()
    end,
    cache_dir = function()
      return cache_dir
    end,
    hash = function()
      return "read_fail_root"
    end,
    notify = function() end,
    make_timer = function()
      return {}
    end,
    clear_timer = function() end,
    run = function(_, _, cb)
      cb({ code = 0, signal = 0, stdout = "src/A.java\n", stderr = "" })
    end,
  }
  java_endpoint.reset()
  local entries, err = wait_find(root, runtime)
  assert_eq(err, nil)
  assert_eq(endpoint_pairs(entries), { "GET /a" })

  write_file(path, "@RestController\nclass A { @GetMapping(\"/a2\") void a() {} }\n")
  fail_read = true
  entries, err = wait_find(root, runtime)
  assert_eq(entries, nil, "read failure must not return endpoint entries")
  assert_match(tostring(err), "cannot read file")
  assert_match(tostring(err), "A%.java")

  fail_read = false
  entries, err = wait_find(root, runtime)
  assert_eq(err, nil)
  assert_eq(endpoint_pairs(entries), { "GET /a2" })
  assert_true(reads >= 2, "failed read must not cache an empty result for the new stat_sig")
end)

test("malformed endpoint entries in disk cache invalidate cache and are reparsed", function()
  local root = make_async_root("bad_cache_entry")
  local path = root .. "/src/A.java"
  write_file(path, "@RestController\nclass A { @GetMapping(\"/a\") void a() {} }\n")
  local cache_dir = tmp .. "/cache_bad_entry"
  local reads = 0
  local runtime = {
    buffer_name = function()
      return path
    end,
    cwd = function()
      return root
    end,
    jdtls_roots = function()
      return {}
    end,
    stat = function(p)
      return vim.uv.fs_stat(p)
    end,
    read_file = function(p)
      reads = reads + 1
      return real_read(p)
    end,
    schedule = function(fn)
      fn()
    end,
    cache_dir = function()
      return cache_dir
    end,
    hash = function()
      return "bad_entry_root"
    end,
    notify = function() end,
    make_timer = function()
      return {}
    end,
    clear_timer = function() end,
    run = function(_, _, cb)
      cb({ code = 0, signal = 0, stdout = "src/A.java\n", stderr = "" })
    end,
  }
  java_endpoint.reset()
  local entries, err = wait_find(root, runtime)
  assert_eq(err, nil)
  assert_eq(endpoint_pairs(entries), { "GET /a" })

  local cache_file = cache_dir .. "/bad_entry_root.json"
  local data = vim.json.decode(real_read(cache_file))
  local file_entry
  for _, v in pairs(data.files) do
    file_entry = v
    break
  end
  file_entry.endpoints[1].class_name = nil
  write_file(cache_file, vim.json.encode(data))

  java_endpoint.reset()
  local reads_before = reads
  entries, err = wait_find(root, runtime)
  assert_eq(err, nil)
  assert_eq(endpoint_pairs(entries), { "GET /a" })
  assert_true(reads > reads_before, "malformed cache entry must force reparse")
  assert_eq(entries[1].class_name, "A")
end)

test("concurrent same-root find_async joins one in-flight scan", function()
  local root = make_async_root("concurrent")
  local path = root .. "/src/A.java"
  write_file(path, "@RestController\nclass A { @GetMapping(\"/a\") void a() {} }\n")
  local cache_dir = tmp .. "/cache_concurrent"
  local run_calls = 0
  local saved_cb
  local runtime = {
    buffer_name = function()
      return path
    end,
    cwd = function()
      return root
    end,
    jdtls_roots = function()
      return {}
    end,
    stat = function(p)
      return vim.uv.fs_stat(p)
    end,
    read_file = real_read,
    schedule = function(fn)
      fn()
    end,
    cache_dir = function()
      return cache_dir
    end,
    hash = function()
      return "concurrent_root"
    end,
    notify = function() end,
    make_timer = function()
      return {}
    end,
    clear_timer = function() end,
    run = function(_, _, cb)
      run_calls = run_calls + 1
      saved_cb = cb
    end,
  }
  java_endpoint.reset()
  local r1, r2
  java_endpoint.find_async({ root = root, runtime = runtime }, function(entries)
    r1 = entries
  end)
  java_endpoint.find_async({ root = root, runtime = runtime }, function(entries)
    r2 = entries
  end)
  assert_eq(run_calls, 1)
  assert_eq(r1, nil)
  assert_eq(r2, nil)
  saved_cb({ code = 0, signal = 0, stdout = "src/A.java\n", stderr = "" })
  assert_eq(endpoint_pairs(r1), { "GET /a" })
  assert_eq(endpoint_pairs(r2), { "GET /a" })
  assert_eq(run_calls, 1)
end)

test("progress timer is owned by shared scan, notifies once and cleans up", function()
  local root = make_async_root("timer")
  local path = root .. "/src/A.java"
  write_file(path, "@RestController\nclass A { @GetMapping(\"/a\") void a() {} }\n")
  local cache_dir = tmp .. "/cache_timer"
  local timers = {}
  local cleared = {}
  local notified = {}
  local saved_cb
  local runtime = {
    buffer_name = function()
      return path
    end,
    cwd = function()
      return root
    end,
    jdtls_roots = function()
      return {}
    end,
    stat = function(p)
      return vim.uv.fs_stat(p)
    end,
    read_file = real_read,
    schedule = function(fn)
      fn()
    end,
    cache_dir = function()
      return cache_dir
    end,
    hash = function()
      return "timer_root"
    end,
    notify = function(msg, level)
      notified[#notified + 1] = { msg = msg, level = level }
    end,
    make_timer = function(fn, ms)
      local h = {
        fn = fn,
        ms = ms,
        stopped = false,
        closed = false,
        stop = function(self)
          self.stopped = true
        end,
        close = function(self)
          self.closed = true
        end,
      }
      timers[#timers + 1] = h
      return h
    end,
    clear_timer = function(h)
      cleared[#cleared + 1] = h
      if h and not h.stopped then
        h:stop()
      end
      if h and not h.closed then
        h:close()
      end
    end,
    run = function(_, _, cb)
      saved_cb = cb
    end,
  }
  java_endpoint.reset()
  local r1, r2
  java_endpoint.find_async({ root = root, runtime = runtime }, function(entries)
    r1 = entries
  end)
  java_endpoint.find_async({ root = root, runtime = runtime }, function(entries)
    r2 = entries
  end)
  assert_eq(#timers, 1, "one shared timer for repeated opens")
  assert_eq(timers[1].ms, java_endpoint.PROGRESS_DELAY_MS)
  timers[1].fn()
  timers[1].fn()
  assert_eq(#notified, 1, "progress notification fires at most once")
  assert_match(notified[1].msg, "indexing")
  saved_cb({ code = 0, signal = 0, stdout = "src/A.java\n", stderr = "" })
  assert_eq(#cleared, 1)
  assert_true(timers[1].stopped and timers[1].closed, "timer cleaned after completion")
  assert_eq(endpoint_pairs(r1), { "GET /a" })
  assert_eq(endpoint_pairs(r2), { "GET /a" })

  -- error path cleans timer and reports error
  java_endpoint.reset()
  timers = {}
  cleared = {}
  local error_root = make_async_root("timer_error")
  local error_path = error_root .. "/src/A.java"
  write_file(error_path, "@RestController\nclass A { @GetMapping(\"/a\") void a() {} }\n")
  runtime.buffer_name = function()
    return error_path
  end
  runtime.cwd = function()
    return error_root
  end
  runtime.hash = function()
    return "timer_error_root"
  end
  local r3, e3
  java_endpoint.find_async({ root = error_root, runtime = runtime }, function(entries, err)
    r3 = entries
    e3 = err
  end)
  assert_eq(#timers, 1)
  saved_cb({ code = 2, signal = 0, stdout = "", stderr = "rg failed" })
  assert_eq(r3, nil)
  assert_true(e3 ~= nil, "error returned")
  assert_match(e3, "rg failed")
  assert_eq(#cleared, 1)
end)

test("reset clears active scan timer and prevents late notification", function()
  local root = make_async_root("reset_timer")
  local path = root .. "/src/A.java"
  write_file(path, "@RestController\nclass A { @GetMapping(\"/a\") void a() {} }\n")
  local timers = {}
  local notified = {}
  local runtime = {
    buffer_name = function()
      return path
    end,
    cwd = function()
      return root
    end,
    jdtls_roots = function()
      return {}
    end,
    stat = function(p)
      return vim.uv.fs_stat(p)
    end,
    read_file = real_read,
    schedule = function(fn)
      fn()
    end,
    cache_dir = function()
      return tmp .. "/cache_reset_timer"
    end,
    hash = function()
      return "reset_timer_root"
    end,
    notify = function(msg)
      notified[#notified + 1] = msg
    end,
    make_timer = function(fn)
      local h = {
        fn = fn,
        stopped = false,
        closed = false,
        stop = function(self)
          self.stopped = true
        end,
        close = function(self)
          self.closed = true
        end,
      }
      timers[#timers + 1] = h
      return h
    end,
    clear_timer = function(h)
      if h then
        h:stop()
        h:close()
      end
    end,
    run = function() end,
  }
  java_endpoint.reset()
  java_endpoint.find_async({ root = root, runtime = runtime }, function() end)
  assert_eq(#timers, 1)
  java_endpoint.reset()
  assert_true(timers[1].stopped and timers[1].closed)
  timers[1].fn()
  assert_eq(#notified, 0, "late timer callback after reset must not notify")
end)

-- ---------------------------------------------------------------------------
-- Task 4: picker, commands and facade
-- ---------------------------------------------------------------------------

test("picker entry maker uses byte column for preview", function()
  local endpoint = {
    method = "GET",
    path = "/api/list",
    class_name = "C",
    method_name = "list",
    filename = "/svc/src/C.java",
    lnum = 10,
    col_byte = 37,
    col_cp = 34,
    display = "GET  /api/list  C#list  src/C.java",
    ordinal = "GET /api/list C list src/C.java",
  }
  local entry = java_endpoint.entry_maker(endpoint)
  assert_eq(entry.value, endpoint)
  assert_eq(entry.display, endpoint.display)
  assert_eq(entry.ordinal, endpoint.ordinal)
  assert_eq(entry.path, "/svc/src/C.java")
  assert_eq(entry.filename, "/svc/src/C.java")
  assert_eq(entry.lnum, 10)
  assert_eq(entry.col, 38)
end)

test("picker open selects, jumps and notifies jump errors", function()
  local endpoint = { method = "GET", path = "/a", filename = "/x/A.java", lnum = 1, col_byte = 1, col_cp = 1 }
  local find_opts, find_cb
  local presented, present_opts, select_cb
  local jump_endpoint
  local jump_result = { true, nil }
  local notifications = {}
  local shown_handle
  local runtime = {
    find = function(opts, cb)
      find_opts = opts
      find_cb = cb
    end,
    present = function(entries, opts, on_select)
      presented = entries
      present_opts = opts
      select_cb = on_select
      shown_handle = { closed = false, close = function(self) self.closed = true end }
      return shown_handle
    end,
    notify = function(msg, level)
      notifications[#notifications + 1] = { msg = msg, level = level }
    end,
    jump = function(r)
      jump_endpoint = r
      return jump_result[1], jump_result[2]
    end,
  }
  java_endpoint.open({ query = "foo", runtime = runtime })
  assert_eq(find_opts.query, "foo")
  find_cb({ endpoint }, nil)
  assert_eq(presented, { endpoint })
  assert_eq(present_opts.query, "foo")
  assert_eq(#notifications, 0)
  select_cb(endpoint)
  assert_eq(jump_endpoint, endpoint)
  assert_eq(#notifications, 0)

  jump_result = { false, "file gone" }
  select_cb(endpoint)
  assert_eq(#notifications, 1)
  assert_eq(notifications[1].level, vim.log.levels.ERROR)
  assert_match(notifications[1].msg, "file gone")

  -- find error notifies and does not present
  java_endpoint.open({ runtime = runtime })
  find_cb(nil, "rg failed")
  assert_eq(#notifications, 2)
  assert_eq(notifications[2].level, vim.log.levels.ERROR)
  assert_match(notifications[2].msg, "rg failed")
end)

test("picker repeated opens ignore superseded callbacks and close prior picker", function()
  local find_cbs = {}
  local presented = {}
  local handles = {}
  local runtime = {
    find = function(_, cb)
      find_cbs[#find_cbs + 1] = cb
    end,
    present = function(entries, opts)
      local handle = {
        entries = entries,
        opts = opts,
        closed = false,
        close = function(self)
          self.closed = true
        end,
      }
      handles[#handles + 1] = handle
      presented[#presented + 1] = { entries = entries, opts = opts }
      return handle
    end,
    notify = function() end,
    jump = function()
      return true
    end,
  }
  local r1 = { method = "GET", path = "/a" }
  local r2 = { method = "GET", path = "/b" }
  local r3 = { method = "GET", path = "/c" }

  java_endpoint.open({ query = "one", runtime = runtime })
  java_endpoint.open({ query = "two", runtime = runtime })
  assert_eq(#find_cbs, 2)
  assert_eq(#presented, 0)

  -- superseded first callback must be ignored
  find_cbs[1]({ r1 }, nil)
  assert_eq(#presented, 0)
  find_cbs[2]({ r2 }, nil)
  assert_eq(#presented, 1)
  assert_eq(presented[1].entries, { r2 })
  assert_eq(presented[1].opts.query, "two")
  assert_eq(#handles, 1)

  -- opening again closes prior picker immediately
  java_endpoint.open({ query = "three", runtime = runtime })
  assert_true(handles[1].closed, "prior picker closed on new open")
  find_cbs[3]({ r3 }, nil)
  assert_eq(#handles, 2)
  assert_eq(handles[2].entries, { r3 })

  -- old callback after latest present is ignored too
  find_cbs[2]({ r2 }, nil)
  assert_eq(#handles, 2)
end)

test("default picker closes via prompt buffer, not Picker:close", function()
  local names = {
    "telescope.pickers",
    "telescope.finders",
    "telescope.config",
    "telescope.actions",
    "telescope.actions.state",
  }
  local saved_loaded, saved_preload = {}, {}
  for _, name in ipairs(names) do
    saved_loaded[name] = package.loaded[name]
    saved_preload[name] = package.preload[name]
  end
  local closed = {}
  local picker_opts
  local prompt_attached = false
  package.loaded["telescope.pickers"] = nil
  package.loaded["telescope.finders"] = nil
  package.loaded["telescope.config"] = nil
  package.loaded["telescope.actions"] = nil
  package.loaded["telescope.actions.state"] = nil
  package.preload["telescope.pickers"] = function()
    return {
      new = function(opts, config)
        picker_opts = opts
        return {
          find = function()
            if config.attach_mappings then
              config.attach_mappings(42, function() end)
              prompt_attached = true
            end
          end,
        }
      end,
    }
  end
  package.preload["telescope.finders"] = function()
    return { new_table = function() return {} end }
  end
  package.preload["telescope.config"] = function()
    return { values = { generic_sorter = function() return {} end } }
  end
  package.preload["telescope.actions"] = function()
    return {
      close = function(bufnr)
        closed[#closed + 1] = bufnr
      end,
    }
  end
  package.preload["telescope.actions.state"] = function()
    return { get_selected_entry = function() return nil end }
  end
  local ok, err = pcall(function()
    local handle = java_endpoint.runtime.present({}, { query = "needle" }, function() end)
    assert_eq(picker_opts.default_text, "needle")
    assert_true(prompt_attached, "attach_mappings ran")
    handle.close()
    assert_eq(closed, { 42 })
  end)
  for _, name in ipairs(names) do
    package.loaded[name] = saved_loaded[name]
    package.preload[name] = saved_preload[name]
  end
  if not ok then
    error(err, 0)
  end
end)

test("core.java facade and Endpoints command are wired", function()
  local java = require("core.java")
  assert_eq(type(java.open_endpoints), "function")
  assert_eq(type(java.find_endpoints_async), "function")
  local commands = require("core.commands")
  local found
  for _, cmd in ipairs(commands.defaults) do
    if cmd.name == "Endpoints" then
      found = cmd
      break
    end
  end
  assert_true(found ~= nil, "Endpoints command registered in defaults")
  assert_eq(found.opts.nargs, "*")
end)

vim.fn.delete(tmp, "rf")
print(string.format("%d passed, %d failed", passed, failed))
if failed > 0 then
  os.exit(1)
end
