-- herdr integration: make this nvim instance restorable after a herdr restart.
--
-- herdr restores pane layout and cwd, but it only re-runs a resume command for
-- panes that reported one. nvim is not an agent, so report one ourselves:
-- `nvim -S <session>` with a per-instance session file, and let herdr run it in
-- the restored pane. Nothing happens outside herdr.
--
-- Scope: this restores the buffer list, window layout and cwd that were saved
-- while nvim was running. It does not restore unsaved buffer contents, and it
-- does not restore after a clean `:q` (herdr clears the resume when the pane
-- returns to an idle shell).
--
-- Modules: ignore.lua holds transient-buffer rules, paths.lua session paths
-- and ownership checks, state.lua herdr's persisted session.json format,
-- client.lua the herdr process protocol, and session.lua writes/prunes files.
--
-- See docs/nvim/herdr.md for the full behavior, configuration and limitations.

local ignore = require("core.herdr.ignore")
local paths = require("core.herdr.paths")
local session = require("core.herdr.session")
local client = require("core.herdr.client")

local M = {}

local SAVE_INTERVAL_MS = 30000
local SAVE_DEBOUNCE_MS = 1000

---@return boolean
---@return string|nil
local function is_transient_edit()
  return ignore.is_transient({
    started_with_stdin = M._started_with_stdin,
  })
end

---@return boolean
---@return string|nil
local function save()
  if M._saving then
    return false, "save in progress"
  end
  if not M._path then
    M._last_save = { ok = false, reason = "no session path", at = os.time() }
    return false, "no session path"
  end

  local transient, reason = is_transient_edit()
  if transient then
    M._last_save = { ok = false, reason = reason, at = os.time(), path = M._path }
    return false, reason
  end

  M._saving = true
  local called, ok, err = pcall(session.write, M._path)
  M._saving = false
  if not called then
    ok, err = false, tostring(ok)
  end

  M._last_save = { ok = ok, reason = err, at = os.time(), path = M._path }
  return ok, err
end

---@return boolean
local function report()
  if not M._bin or not M._pane or not M._path then
    M._last_report = { ok = false, code = nil, stderr = "not set up", at = os.time() }
    return false
  end

  return client.report(M._bin, M._pane, M._path, function(result)
    M._last_report = result
  end)
end

local function stop_timer()
  if M._timer then
    pcall(function()
      M._timer:stop()
      M._timer:close()
    end)
    M._timer = nil
  end
end

local function stop_debounce()
  if M._save_timer then
    pcall(function()
      M._save_timer:stop()
      M._save_timer:close()
    end)
    M._save_timer = nil
  end
end

local function stop_timers()
  stop_debounce()
  stop_timer()
end

---Save one second after the last structural change, so a burst of BufEnter /
---WinEnter events collapses into one mksession call.
local function schedule_save()
  if not M._setup or M._saving then
    return
  end

  stop_debounce()
  local timer = vim.uv.new_timer()
  if not timer then
    return
  end

  M._save_timer = timer
  timer:start(SAVE_DEBOUNCE_MS, 0, vim.schedule_wrap(function()
    if M._save_timer == timer then
      M._save_timer = nil
    end
    pcall(function()
      timer:stop()
      timer:close()
    end)
    save()
  end))
end

local function try_setup()
  if M._setup then
    return
  end

  local transient, reason = is_transient_edit()
  if transient then
    M._skip_reason = reason
    -- Do not permanently disable: wait until a stable buffer is entered.
    local group = vim.api.nvim_create_augroup("herdr_session_retry", { clear = true })
    vim.api.nvim_create_autocmd({ "BufEnter", "BufWinEnter" }, {
      group = group,
      callback = function()
        local still, why = is_transient_edit()
        if still then
          M._skip_reason = why
          return
        end
        pcall(vim.api.nvim_del_augroup_by_name, "herdr_session_retry")
        try_setup()
      end,
    })
    return
  end

  local dir = paths.session_dir()
  if not dir then
    M._skip_reason = "state dir unavailable"
    return
  end

  local path = paths.restored_session(dir) or paths.new_session(dir)
  session.prune_orphans(dir, path)
  M._path = path

  local ok, err = save()
  if not ok then
    M._skip_reason = err or "mksession failed"
    return
  end

  M._setup = true
  M._skip_reason = nil
  vim.g.herdr_session_setup = true

  local group = vim.api.nvim_create_augroup("herdr_session", { clear = true })
  vim.api.nvim_create_autocmd({
    "BufDelete",
    "BufEnter",
    "BufWipeout",
    "BufWinEnter",
    "BufWritePost",
    "DirChanged",
    "FocusGained",
    "TabEnter",
    "VimResume",
    "WinEnter",
  }, {
    group = group,
    callback = schedule_save,
  })
  vim.api.nvim_create_autocmd("VimLeavePre", {
    group = group,
    callback = function()
      save()
      stop_timers()
    end,
  })

  M._timer = vim.uv.new_timer()
  if M._timer then
    M._timer:start(SAVE_INTERVAL_MS, SAVE_INTERVAL_MS, vim.schedule_wrap(save))
  end

  report()
end

function M.config()
  if M._config_started or vim.g.herdr_session_setup then
    return
  end
  M._config_started = true

  local function start()
    local bin, pane = client.context()
    if not bin then
      return
    end
    M._bin, M._pane = bin, pane

    if vim.g.herdr_session_enabled == false then
      M._skip_reason = "disabled"
      return
    end

    client.preflight(bin, pane, function(ok, reason)
      if not ok then
        M._skip_reason = reason
        return
      end
      try_setup()
    end)
  end

  if vim.v.vim_did_enter == 1 then
    start()
    return
  end

  local group = vim.api.nvim_create_augroup("herdr", { clear = true })
  vim.api.nvim_create_autocmd("VimEnter", {
    group = group,
    once = true,
    callback = start,
  })
end

---@return table
function M.status()
  return {
    in_herdr = M._pane ~= nil,
    pane = M._pane,
    setup = M._setup == true,
    session_file = M._path,
    skip_reason = M._skip_reason,
    last_save = M._last_save,
    last_report = M._last_report,
    timer = M._timer ~= nil,
    save_timer = M._save_timer ~= nil,
  }
end

local function define_command(name, fn, desc)
  pcall(vim.api.nvim_del_user_command, name)
  vim.api.nvim_create_user_command(name, fn, { desc = desc })
end

define_command("HerdrSessionStatus", function()
  local s = M.status()
  local function fmt_time(t)
    return t and os.date("%Y-%m-%d %H:%M:%S", t) or "-"
  end

  local lines = {
    "herdr-nvim:",
    "  in_herdr: " .. tostring(s.in_herdr),
    "  pane: " .. tostring(s.pane or "-"),
    "  setup: " .. tostring(s.setup),
    "  session_file: " .. tostring(s.session_file or "-"),
    "  timer: " .. tostring(s.timer),
    "  save_timer: " .. tostring(s.save_timer),
    "  skip_reason: " .. tostring(s.skip_reason or "-"),
  }

  if s.last_save then
    local line = "  last_save: " .. tostring(s.last_save.ok) .. " at " .. fmt_time(s.last_save.at)
    if s.last_save.reason then
      line = line .. " (" .. tostring(s.last_save.reason) .. ")"
    end
    lines[#lines + 1] = line
  end

  if s.last_report then
    local line = "  last_report: code=" .. tostring(s.last_report.code) .. " at " .. fmt_time(s.last_report.at)
    if s.last_report.stderr and s.last_report.stderr ~= "" then
      line = line .. " stderr=" .. s.last_report.stderr:sub(1, 300)
    end
    lines[#lines + 1] = line
  end

  vim.notify(table.concat(lines, "\n"), vim.log.levels.INFO, { title = "herdr" })
end, "Show herdr nvim session status")

define_command("HerdrSessionReport", function()
  if not M._setup or not M._path then
    vim.notify("herdr: not set up", vim.log.levels.WARN, { title = "herdr" })
    return
  end
  report()
  vim.notify("herdr: report sent", vim.log.levels.INFO, { title = "herdr" })
end, "Re-report this nvim pane to herdr")

local stdin_group = vim.api.nvim_create_augroup("herdr_session_stdin", { clear = true })
vim.api.nvim_create_autocmd("StdinReadPre", {
  group = stdin_group,
  callback = function()
    M._started_with_stdin = true
  end,
})

return M
