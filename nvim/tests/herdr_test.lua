#!/usr/bin/env nvim -l
-- Headless unit tests for nvim/lua/core/herdr/*.
-- Run from the repository root:
--   nvim --headless -u NONE -l nvim/tests/herdr_test.lua

local script = debug.getinfo(1, "S").source:sub(2)
local test_dir = vim.fn.fnamemodify(script, ":p:h")
local nvim_root = vim.fn.fnamemodify(test_dir, ":h")
package.path = nvim_root .. "/lua/?.lua;" .. nvim_root .. "/lua/?/init.lua;" .. package.path

local root = vim.fn.tempname()
vim.fn.mkdir(root, "p")
vim.env.XDG_STATE_HOME = root .. "/state"
vim.env.HOME = root .. "/home"
vim.env.HERDR_CONFIG_PATH = root .. "/herdr/config.toml"
vim.env.HERDR_ENV = nil
vim.env.NVIM = nil
vim.env.HERDR_BIN_PATH = nil
vim.env.HERDR_PANE_ID = nil
vim.fn.mkdir(root .. "/home", "p")
vim.fn.mkdir(root .. "/herdr", "p")

local util = require("core.herdr.util")
local ignore = require("core.herdr.ignore")
local paths = require("core.herdr.paths")
local state = require("core.herdr.state")
local session = require("core.herdr.session")
local client = require("core.herdr.client")

local passed, failed = 0, 0

local function fail(msg)
  error(msg, 2)
end

local function assert_eq(actual, expected, msg)
  if actual ~= expected then
    fail((msg or "assertion failed") .. ": expected " .. vim.inspect(expected) .. ", got " .. vim.inspect(actual))
  end
end

local function assert_true(value, msg)
  if not value then
    fail(msg or "expected truthy value")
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
  local f = assert(io.open(path, "w"))
  f:write(content)
  f:close()
end

local function write_json(path, value)
  write_file(path, vim.json.encode(value))
end

local function fresh_buf(opts)
  local buf = vim.api.nvim_create_buf(false, true)
  if opts then
    for k, v in pairs(opts) do
      if k == "name" then
        vim.api.nvim_buf_set_name(buf, v)
      else
        vim.bo[buf][k] = v
      end
    end
  end
  return buf
end

test("util.has_control_bytes", function()
  assert_eq(util.has_control_bytes("normal/path.vim"), false)
  assert_eq(util.has_control_bytes("bad\npath"), true)
  assert_eq(util.has_control_bytes("bad\rpath"), true)
  assert_eq(util.has_control_bytes("bad\0path"), true)
  assert_eq(util.has_control_bytes(42), true)
  assert_eq(util.has_control_bytes(nil), true)
end)

test("util.random_hex", function()
  local hex = util.random_hex(8)
  assert_match(hex, "^[0-9a-f]+$")
  assert_eq(#hex, 16)
end)

test("ignore.is_transient rules", function()
  assert_eq(ignore.is_transient({ started_with_stdin = true }), true)
  local ok, reason = ignore.is_transient({ started_with_stdin = true })
  assert_eq(ok, true)
  assert_eq(reason, "stdin")

  local buf = fresh_buf({ filetype = "gitcommit" })
  ok, reason = ignore.is_transient()
  assert_eq(ok, true)
  assert_eq(reason, "filetype:gitcommit")
  vim.api.nvim_buf_delete(buf, { force = true })

  buf = fresh_buf({ name = "/Users/hermes/COMMIT_EDITMSG" })
  ok, reason = ignore.is_transient()
  assert_eq(ok, true)
  assert_eq(reason, "basename:COMMIT_EDITMSG")
  vim.api.nvim_buf_delete(buf, { force = true })

  buf = fresh_buf({ name = "/Users/hermes/claude-prompt-xyz" })
  ok, reason = ignore.is_transient()
  assert_eq(ok, true)
  assert_eq(reason, "basename:claude-prompt-xyz")
  vim.api.nvim_buf_delete(buf, { force = true })

  buf = fresh_buf({ name = "/tmp/some-file.txt" })
  ok, reason = ignore.is_transient()
  assert_eq(ok, true)
  assert_match(reason, "^path:/.*tmp/$")
  vim.api.nvim_buf_delete(buf, { force = true })

  vim.g.herdr_session_ignore = {
    filetypes = { "customft" },
    basenames = { "secret.txt" },
    prefixes = { "/Users/hermes/private/" },
  }
  buf = fresh_buf({ filetype = "customft" })
  ok, reason = ignore.is_transient()
  assert_eq(ok, true)
  assert_eq(reason, "filetype:customft")
  vim.api.nvim_buf_delete(buf, { force = true })

  buf = fresh_buf({ name = "/Users/hermes/secret.txt" })
  ok, reason = ignore.is_transient()
  assert_eq(ok, true)
  assert_eq(reason, "basename:secret.txt")
  vim.api.nvim_buf_delete(buf, { force = true })

  buf = fresh_buf({ name = "/Users/hermes/private/data.txt" })
  ok, reason = ignore.is_transient()
  assert_eq(ok, true)
  assert_eq(reason, "path:/Users/hermes/private/")
  vim.api.nvim_buf_delete(buf, { force = true })
  vim.g.herdr_session_ignore = nil

  ok, reason = ignore.is_transient()
  assert_eq(ok, false)
  assert_eq(reason, nil)
end)

test("paths canonicalization and ownership", function()
  local dir = root .. "/sessions"
  vim.fn.mkdir(dir, "p")
  local real_dir = paths.canonical_dir(dir)
  assert_true(real_dir)

  local file = dir .. "/nvim-123-100-200.vim"
  write_file(file, "let SessionLoad = 1\n")
  vim.uv.fs_chmod(file, tonumber("600", 8))
  local real_file = paths.canonical_file(file)
  assert_eq(real_file, real_dir .. "/nvim-123-100-200.vim")
  assert_eq(paths.is_our_session(real_dir, file), true)

  local link = dir .. "/link.vim"
  vim.uv.fs_symlink(file, link)
  assert_eq(paths.canonical_file(link), nil)

  local badname = dir .. "/not-a-session.vim"
  write_file(badname, "")
  vim.uv.fs_chmod(badname, tonumber("600", 8))
  assert_eq(paths.is_our_session(real_dir, badname), false)

  local nested = dir .. "/nested"
  vim.fn.mkdir(nested, "p")
  local nested_file = nested .. "/nvim-123-100-200.vim"
  write_file(nested_file, "")
  vim.uv.fs_chmod(nested_file, tonumber("600", 8))
  assert_eq(paths.is_our_session(real_dir, nested_file), false)

  vim.uv.fs_chmod(file, tonumber("660", 8))
  assert_eq(paths.is_our_session(real_dir, file), false)
  vim.uv.fs_chmod(file, tonumber("600", 8))

  local new_path = paths.new_session(real_dir)
  assert_true(vim.startswith(new_path, real_dir .. "/nvim-"), new_path)
  assert_match(new_path, "^.*/nvim%-%d+%-%d+%-%d+%.vim$")
end)

test("state.referenced_sessions semantics", function()
  local session_dir = root .. "/state_sessions"
  vim.fn.mkdir(session_dir, "p")
  local real_dir = paths.canonical_dir(session_dir)
  local ref_file = session_dir .. "/nvim-123-111-222.vim"
  write_file(ref_file, "let SessionLoad = 1\n")
  vim.uv.fs_chmod(ref_file, tonumber("600", 8))
  local real_ref = paths.canonical_file(ref_file)

  -- Empty herdr config root.
  assert_eq(state.referenced_sessions(real_dir), nil)

  -- Corrupt-only state.
  local herdr_root = root .. "/herdr"
  vim.fn.mkdir(herdr_root, "p")
  write_file(herdr_root .. "/session.json", "{not json")
  assert_eq(state.referenced_sessions(real_dir), nil)

  -- Valid JSON without references.
  write_file(herdr_root .. "/session.json", vim.json.encode({ panes = {} }))
  local refs = state.referenced_sessions(real_dir)
  assert_eq(type(refs), "table")
  assert_eq(next(refs), nil)

  -- Top-level session reference.
  write_json(herdr_root .. "/session.json", {
    workspace = {
      panes = {
        {
          agent_resume = {
            argv = { "nvim", "-S", ref_file },
          },
        },
      },
    },
  })
  refs = state.referenced_sessions(real_dir)
  assert_eq(refs[real_ref], true)

  -- Named session reference and nested agent_resume traversal.
  vim.fn.mkdir(herdr_root .. "/sessions/probe", "p")
  write_json(herdr_root .. "/sessions/probe/session.json", {
    nested = {
      agent_resume = {
        argv = { "nvim", "-S", ref_file },
      },
    },
  })
  refs = state.referenced_sessions(real_dir)
  assert_eq(refs[real_ref], true)

  -- Corrupt named session alongside valid top-level must not discard valid refs.
  write_file(herdr_root .. "/sessions/probe/session.json", "{broken")
  refs = state.referenced_sessions(real_dir)
  assert_eq(type(refs), "table")
  assert_eq(refs[real_ref], true)

  -- Reference outside the session directory is ignored.
  local outside = root .. "/outside.vim"
  write_file(outside, "")
  vim.uv.fs_chmod(outside, tonumber("600", 8))
  write_json(herdr_root .. "/session.json", {
    agent_resume = { argv = { "nvim", "-S", outside } },
  })
  refs = state.referenced_sessions(real_dir)
  assert_eq(type(refs), "table")
  assert_eq(next(refs), nil)
end)

test("session.write atomic write and sessionoptions restore", function()
  local dir = root .. "/write_sessions"
  vim.fn.mkdir(dir, "p")
  local path = dir .. "/nvim-1-100-200.vim"
  local saved = vim.o.sessionoptions
  vim.o.sessionoptions = "blank,buffers"
  local ok, err = session.write(path)
  vim.o.sessionoptions = saved
  assert_eq(ok, true, err)
  assert_eq(err, nil)
  local st = vim.uv.fs_stat(path)
  assert_true(st and st.type == "file")
  assert_eq(tonumber(string.format("%o", st.mode)), 100600)
  local names = vim.fn.readdir(dir)
  for _, name in ipairs(names) do
    assert_true(not name:find("%.tmp%."), "leftover tmp file: " .. name)
  end

  local bad = session.write("bad\npath")
  assert_eq(bad, false)
  local missing = session.write(root .. "/missing/nvim-1-1-1.vim")
  assert_eq(missing, false)
end)

test("session.write restores sessionoptions on mksession failure", function()
  local dir = root .. "/fail_sessions"
  vim.fn.mkdir(dir, "p")
  local path = dir .. "/nvim-1-100-200.vim"
  local orig_cmd = vim.api.nvim_cmd
  local saved = vim.o.sessionoptions
  vim.o.sessionoptions = "blank,buffers"
  local orig_options = vim.o.sessionoptions
  local ok_call, err_call = pcall(function()
    vim.api.nvim_cmd = function()
      error("boom")
    end
    local ok, err = session.write(path)
    assert_eq(ok, false)
    assert_match(err, "mksession: ")
    assert_eq(vim.o.sessionoptions, orig_options)
  end)
  vim.api.nvim_cmd = orig_cmd
  vim.o.sessionoptions = saved
  assert_true(ok_call, err_call)
end)

test("session.prune_orphans", function()
  local dir = root .. "/prune_sessions"
  vim.fn.mkdir(dir, "p")
  local real_dir = paths.canonical_dir(dir)
  local now = os.time()
  local old = now - (8 * 24 * 60 * 60)
  local stale_tmp = dir .. "/stale.tmp.old"
  local fresh_tmp = dir .. "/fresh.tmp.new"
  local old_orphan = dir .. "/nvim-999999-1-1.vim"
  local fresh_orphan = dir .. "/nvim-999998-1-1.vim"
  local referenced = dir .. "/nvim-999997-1-1.vim"
  local keep = dir .. "/nvim-999996-1-1.vim"
  for _, path in ipairs({ stale_tmp, fresh_tmp, old_orphan, fresh_orphan, referenced, keep }) do
    write_file(path, "session\n")
    vim.uv.fs_chmod(path, tonumber("600", 8))
  end
  vim.uv.fs_utime(stale_tmp, old, old)
  vim.uv.fs_utime(old_orphan, old, old)
  vim.uv.fs_utime(referenced, old, old)
  vim.uv.fs_utime(keep, old, old)

  local herdr_root = root .. "/herdr"
  write_json(herdr_root .. "/session.json", {
    agent_resume = { argv = { "nvim", "-S", referenced } },
  })

  session.prune_orphans(real_dir, keep)
  assert_eq(vim.uv.fs_stat(stale_tmp), nil, "stale tmp should be removed")
  assert_true(vim.uv.fs_stat(fresh_tmp), "fresh tmp should remain")
  assert_eq(vim.uv.fs_stat(old_orphan), nil, "old orphan should be removed")
  assert_true(vim.uv.fs_stat(fresh_orphan), "fresh orphan should remain")
  assert_true(vim.uv.fs_stat(referenced), "referenced file should remain")
  assert_true(vim.uv.fs_stat(keep), "keep file should remain")

  -- Fail closed when herdr state cannot be read.
  local orphan2 = dir .. "/nvim-999995-1-1.vim"
  write_file(orphan2, "session\n")
  vim.uv.fs_chmod(orphan2, tonumber("600", 8))
  vim.uv.fs_utime(orphan2, old, old)
  vim.fn.delete(herdr_root .. "/session.json")
  vim.fn.delete(herdr_root .. "/sessions", "rf")
  session.prune_orphans(real_dir, keep)
  assert_true(vim.uv.fs_stat(orphan2), "pruning must fail closed without herdr state")
end)

test("client.context gates", function()
  local fake_bin = root .. "/fake-herdr"
  write_file(fake_bin, "#!/bin/sh\nexit 0\n")
  vim.uv.fs_chmod(fake_bin, tonumber("755", 8))
  local orig_uis = vim.api.nvim_list_uis
  vim.api.nvim_list_uis = function()
    return { { stdout_tty = true, stdin_tty = true } }
  end
  local function reset()
    vim.env.HERDR_ENV = "1"
    vim.env.NVIM = nil
    vim.env.HERDR_BIN_PATH = fake_bin
    vim.env.HERDR_PANE_ID = "p1"
  end
  local ok, err = pcall(function()
    reset()
    local bin, pane = client.context()
    assert_eq(bin, fake_bin)
    assert_eq(pane, "p1")

    vim.env.HERDR_ENV = "0"
    assert_eq(client.context(), nil)
    reset()
    vim.env.NVIM = "/tmp/parent.sock"
    assert_eq(client.context(), nil)
    reset()
    vim.env.HERDR_PANE_ID = "p\n1"
    assert_eq(client.context(), nil)
    reset()
    vim.env.HERDR_BIN_PATH = root .. "/missing"
    assert_eq(client.context(), nil)
    reset()
    vim.api.nvim_list_uis = function()
      return {}
    end
    assert_eq(client.context(), nil)
  end)
  vim.api.nvim_list_uis = orig_uis
  vim.env.HERDR_ENV = nil
  vim.env.HERDR_BIN_PATH = nil
  vim.env.HERDR_PANE_ID = nil
  assert_true(ok, err)
end)

test("client.preflight argv, callback scheduling, successes and failures", function()
  local orig_system = vim.system
  local function with_system(fn, impl)
    vim.system = impl
    local ok, err = pcall(fn)
    vim.system = orig_system
    assert_true(ok, err)
  end

  local cases = {
    {
      name = "success",
      obj = { code = 0, stdout = vim.json.encode({ result = { pane = {} } }), stderr = "" },
      expect_ok = true,
      expect_reason = nil,
    },
    {
      name = "agent pane",
      obj = { code = 0, stdout = vim.json.encode({ result = { pane = { agent = "claude" } } }), stderr = "" },
      expect_ok = false,
      expect_reason = "agent pane: claude",
    },
    {
      name = "agent session",
      obj = {
        code = 0,
        stdout = vim.json.encode({ result = { pane = { agent_session = { agent = "claude" } } } }),
        stderr = "",
      },
      expect_ok = false,
      expect_reason = "agent session: claude",
    },
    {
      name = "working without agent",
      obj = { code = 0, stdout = vim.json.encode({ result = { pane = { agent_status = "working" } } }), stderr = "" },
      expect_ok = false,
      expect_reason = "agent status: working",
    },
    {
      name = "non-zero",
      obj = { code = 2, stdout = "", stderr = "no such pane\n" },
      expect_ok = false,
      expect_reason = "pane get failed: no such pane",
    },
    {
      name = "invalid json",
      obj = { code = 0, stdout = "not-json", stderr = "" },
      expect_ok = false,
      expect_reason = "pane get: invalid json",
    },
  }

  for _, case in ipairs(cases) do
    local capture
    with_system(function()
      capture = { count = 0, result = nil }
      client.preflight("herdr", "p1", function(ok, reason)
        capture.count = capture.count + 1
        capture.result = { ok = ok, reason = reason }
      end)
      assert_eq(capture.count, 0, case.name .. " callback must be scheduled")
      assert_true(capture.argv ~= nil)
      assert_eq(capture.argv[1], "herdr")
      assert_eq(capture.argv[2], "pane")
      assert_eq(capture.argv[3], "get")
      assert_eq(capture.argv[4], "p1")
      assert_eq(capture.opts.timeout, client.PREFLIGHT_TIMEOUT_MS)
      capture.cb(case.obj)
      assert_eq(capture.count, 0, case.name .. " callback must still be scheduled")
      assert_true(vim.wait(200, function()
        return capture.count > 0
      end, 10), case.name .. " callback timeout")
      assert_eq(capture.count, 1, case.name .. " callback count")
      assert_eq(capture.result.ok, case.expect_ok, case.name)
      assert_eq(capture.result.reason, case.expect_reason, case.name)
    end, function(argv, opts, cb)
      capture.argv = argv
      capture.opts = opts
      capture.cb = cb
      return {}
    end)
  end

  -- Spawn failure is synchronous and calls the callback once.
  with_system(function()
    local capture = { count = 0, ok = nil, reason = nil }
    client.preflight("herdr", "p1", function(ok, reason)
      capture.count = capture.count + 1
      capture.ok = ok
      capture.reason = reason
    end)
    assert_eq(capture.count, 1)
    assert_eq(capture.ok, false)
    assert_eq(capture.reason, "pane get spawn failed")
  end, function()
    error("spawn failed")
  end)

  -- Real timeout with a slow fake herdr.
  local slow = root .. "/slow-herdr"
  write_file(slow, "#!/bin/sh\nsleep 2\n")
  vim.uv.fs_chmod(slow, tonumber("755", 8))
  local saved_timeout = client.PREFLIGHT_TIMEOUT_MS
  client.PREFLIGHT_TIMEOUT_MS = 50
  local result = { count = 0 }
  local start = vim.uv.hrtime()
  client.preflight(slow, "p1", function(ok, reason)
    result.count = result.count + 1
    result.ok = ok
    result.reason = reason
  end)
  assert_true(vim.wait(1000, function()
    return result.count > 0
  end, 10), "timeout callback not invoked")
  client.PREFLIGHT_TIMEOUT_MS = saved_timeout
  assert_eq(result.count, 1)
  assert_eq(result.ok, false)
  assert_match(result.reason, "^pane get failed")
  assert_true((vim.uv.hrtime() - start) < 1000 * 1000000, "timeout took too long")
end)

test("client.report argv, scheduling and failure semantics", function()
  local orig_system = vim.system
  local function with_system(fn, impl)
    vim.system = impl
    local ok, err = pcall(fn)
    vim.system = orig_system
    assert_true(ok, err)
  end

  local report_capture = {}
  local function capture_report_cb(argv, opts, cb)
    report_capture.argv = argv
    report_capture.opts = opts
    report_capture.cb = cb
    return {}
  end
  with_system(function()
    local results = {}
    local spawned = client.report("herdr", "p1", "/tmp/session.vim", function(result)
      results[#results + 1] = result
    end)
    assert_eq(spawned, true)
    assert_eq(#results, 0, "report callback must be scheduled")
    assert_eq(report_capture.argv[1], "herdr")
    assert_eq(report_capture.argv[2], "pane")
    assert_eq(report_capture.argv[3], "report-agent")
    assert_eq(report_capture.argv[4], "p1")
    assert_eq(report_capture.argv[5], "--source")
    assert_eq(report_capture.argv[6], "nvim")
    assert_eq(report_capture.argv[7], "--agent")
    assert_eq(report_capture.argv[8], "nvim")
    assert_eq(report_capture.argv[9], "--state")
    assert_eq(report_capture.argv[10], "unknown")
    assert_eq(report_capture.argv[11], "--seq")
    assert_match(report_capture.argv[12], "^%d+$")
    assert_eq(report_capture.argv[13], "--")
    assert_eq(report_capture.argv[14], "nvim")
    assert_eq(report_capture.argv[15], "-S")
    assert_eq(report_capture.argv[16], "/tmp/session.vim")
    assert_eq(report_capture.opts.timeout, client.REPORT_TIMEOUT_MS)
    report_capture.cb({ code = 1, stderr = "nope\n" })
    assert_eq(#results, 0, "report callback must still be scheduled")
    assert_true(vim.wait(200, function()
      return #results > 0
    end, 10))
    assert_eq(#results, 1)
    assert_eq(results[1].ok, false)
    assert_eq(results[1].code, 1)
    assert_eq(results[1].stderr, "nope\n")
    assert_eq(type(results[1].at), "number")
  end, capture_report_cb)

  with_system(function()
    local results = {}
    local spawned = client.report("herdr", "p1", "/tmp/session.vim", function(result)
      results[#results + 1] = result
    end)
    assert_eq(spawned, false)
    assert_eq(#results, 1)
    assert_eq(results[1].ok, false)
    assert_eq(results[1].code, nil)
    assert_eq(results[1].stderr, "spawn failed")
    assert_eq(type(results[1].at), "number")
  end, function()
    error("spawn failed")
  end)
end)

vim.fn.delete(root, "rf")
print(string.format("%d passed, %d failed", passed, failed))
if failed > 0 then
  os.exit(1)
end
