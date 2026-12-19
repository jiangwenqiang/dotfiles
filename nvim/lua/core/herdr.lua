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
-- See docs/nvim/herdr.md for the full behavior, configuration and limitations.

local M = {}

local SESSION_DIR = "herdr"
local SAVE_INTERVAL_MS = 30000
local SAVE_DEBOUNCE_MS = 1000
local ORPHAN_MAX_AGE_SECONDS = 7 * 24 * 60 * 60
local TMP_MAX_AGE_SECONDS = 60 * 60
local REPORT_TIMEOUT_MS = 5000
local PREFLIGHT_TIMEOUT_MS = 5000

-- Deliberately narrow: `terminal` and `globals` can leak sensitive data into
-- the session file, and `options`/`localoptions` can write unrelated globals.
-- `buffers` stays: restoring only the current window would lose the rest.
local SAFE_SESSIONOPTIONS = {
  "blank",
  "buffers",
  "curdir",
  "folds",
  "help",
  "tabpages",
  "winsize",
}

local IGNORED_FILETYPES = {
  gitcommit = true,
  gitrebase = true,
  jj = true,
  crontab = true,
  sudoers = true,
  pass = true,
}

local IGNORED_BASENAMES = {
  COMMIT_EDITMSG = true,
  MERGE_MSG = true,
  ["git-rebase-todo"] = true,
}

local IGNORED_BASENAME_PATTERNS = {
  "^claude%-prompt%-",
}

local IGNORED_PATH_PREFIXES = {
  "/dev/shm/",
  "/tmp/",
  "/private/tmp/",
  "/var/folders/",
  "/private/var/folders/",
}

local function has_control_bytes(s)
  return type(s) ~= "string" or s:find("[\r\n%z]") ~= nil
end

---Extra ignore entries from `vim.g.herdr_session_ignore`.
---@param key string
---@return table<string, boolean>
local function user_ignored(key)
  local cfg = vim.g.herdr_session_ignore
  if type(cfg) ~= "table" or type(cfg[key]) ~= "table" then
    return {}
  end

  local out = {}
  for _, value in ipairs(cfg[key]) do
    if type(value) == "string" and value ~= "" then
      out[value] = true
    end
  end
  return out
end

---@return string[]
local function ignored_prefixes()
  local prefixes = {}
  for _, prefix in ipairs(IGNORED_PATH_PREFIXES) do
    prefixes[#prefixes + 1] = prefix
  end

  local tmp = vim.env.TMPDIR
  if type(tmp) == "string" and tmp ~= "" and not has_control_bytes(tmp) then
    prefixes[#prefixes + 1] = tmp:gsub("/+$", "") .. "/"
  end

  local cfg = vim.g.herdr_session_ignore
  if type(cfg) == "table" and type(cfg.prefixes) == "table" then
    for _, prefix in ipairs(cfg.prefixes) do
      if type(prefix) == "string" and prefix ~= "" then
        prefixes[#prefixes + 1] = prefix
      end
    end
  end

  return prefixes
end

---True when this nvim is an editor for something transient or sensitive.
---Saving a session for a commit message, a piped stdin or an agent prompt file
---would either leak the path or resurrect the wrong editor.
---@return boolean
---@return string|nil
local function is_transient_edit()
  if M._started_with_stdin then
    return true, "stdin"
  end

  local ui = vim.api.nvim_list_uis()[1]
  if ui and ui.stdout_tty and not ui.stdin_tty then
    return true, "stdin"
  end

  for i = 0, vim.fn.argc() - 1 do
    if vim.fn.argv(i) == "-" then
      return true, "stdin-arg"
    end
  end

  local ignored_ft = {}
  for ft in pairs(IGNORED_FILETYPES) do
    ignored_ft[ft] = true
  end
  for ft in pairs(user_ignored("filetypes")) do
    ignored_ft[ft] = true
  end

  local ignored_base = {}
  for base in pairs(IGNORED_BASENAMES) do
    ignored_base[base] = true
  end
  for base in pairs(user_ignored("basenames")) do
    ignored_base[base] = true
  end

  local prefixes = ignored_prefixes()

  for _, buf in ipairs(vim.api.nvim_list_bufs()) do
    if vim.api.nvim_buf_is_valid(buf) then
      local buftype = vim.bo[buf].buftype
      if buftype == "terminal" or buftype == "quickfix" or buftype == "prompt" then
        return true, "buftype:" .. buftype
      end

      local ft = vim.bo[buf].filetype
      if ignored_ft[ft] then
        return true, "filetype:" .. ft
      end

      local name = vim.api.nvim_buf_get_name(buf)
      if name ~= "" then
        local base = vim.fn.fnamemodify(name, ":t")
        if ignored_base[base] then
          return true, "basename:" .. base
        end
        for _, pattern in ipairs(IGNORED_BASENAME_PATTERNS) do
          if base:match(pattern) then
            return true, "basename:" .. base
          end
        end
        for _, prefix in ipairs(prefixes) do
          if vim.startswith(name, prefix) then
            return true, "path:" .. prefix
          end
        end
      end
    end
  end

  return false, nil
end

---The herdr binary and pane this nvim runs in, or nil when not inside herdr.
---@return string|nil bin
---@return string|nil pane
local function herdr_context()
  if vim.env.HERDR_ENV ~= "1" then
    return nil
  end
  -- Nested nvim (e.g. inside :terminal) must not clobber the outer pane's resume.
  if vim.env.NVIM and vim.env.NVIM ~= "" then
    return nil
  end
  -- `nvim --headless` inside herdr has no UI; never report it as restorable.
  if #vim.api.nvim_list_uis() == 0 then
    return nil
  end

  local bin = vim.env.HERDR_BIN_PATH
  local pane = vim.env.HERDR_PANE_ID
  if not bin or bin == "" or not pane or pane == "" then
    return nil
  end
  if has_control_bytes(bin) or has_control_bytes(pane) then
    return nil
  end
  -- herdr was uninstalled but the environment survived: stay quiet.
  if vim.fn.executable(bin) ~= 1 then
    return nil
  end

  return bin, pane
end

---Directory for this instance's session files, created if missing.
---@return string|nil
local function session_dir()
  local ok, state = pcall(vim.fn.stdpath, "state")
  if not ok or type(state) ~= "string" or state == "" then
    return nil
  end

  local dir = state .. "/" .. SESSION_DIR
  if vim.fn.isdirectory(dir) == 0 then
    pcall(vim.fn.mkdir, dir, "p", tonumber("700", 8))
  end
  if vim.fn.isdirectory(dir) == 0 then
    return nil
  end

  pcall(vim.uv.fs_chmod, dir, tonumber("700", 8))
  return dir
end

---Canonical path of an existing regular file, rejecting symlinks.
---@param path string
---@return string|nil
local function canonical_file(path)
  if type(path) ~= "string" or path == "" or has_control_bytes(path) then
    return nil
  end

  local abs = vim.fn.fnamemodify(path, ":p")
  local st = vim.uv.fs_lstat(abs)
  if not st or st.type ~= "file" then
    return nil
  end
  if vim.uv.getuid and st.uid ~= vim.uv.getuid() then
    return nil
  end

  local real = vim.uv.fs_realpath(abs)
  if type(real) ~= "string" or real == "" or has_control_bytes(real) then
    return nil
  end
  return real
end

---@param dir string
---@return string|nil
local function canonical_dir(dir)
  if type(dir) ~= "string" or dir == "" or has_control_bytes(dir) then
    return nil
  end

  local real = vim.uv.fs_realpath(dir)
  if type(real) ~= "string" or real == "" or has_control_bytes(real) then
    return nil
  end
  local st = vim.uv.fs_lstat(real)
  if not st or st.type ~= "directory" then
    return nil
  end
  return real
end

---True when `path` is a regular, user-owned session file directly inside `dir`.
---@param dir string
---@param path string
---@return boolean
local function is_our_session(dir, path)
  local real_dir = canonical_dir(dir)
  local real_path = canonical_file(path)
  if not real_dir or not real_path then
    return false
  end

  local prefix = real_dir .. "/"
  if not vim.startswith(real_path, prefix) then
    return false
  end

  local rel = real_path:sub(#prefix + 1)
  if rel:find("/", 1, true) then
    return false
  end
  if not rel:match("^nvim%-%d+%-%d+%-%d+%.vim$") then
    return false
  end

  local st = vim.uv.fs_lstat(real_path)
  if not st or st.type ~= "file" then
    return false
  end
  if vim.uv.getuid and st.uid ~= vim.uv.getuid() then
    return false
  end
  if bit and st.mode and bit.band(st.mode, tonumber("022", 8)) ~= 0 then
    return false
  end

  return true
end

---Directory that holds herdr's `session.json` and named sessions.
---@return string|nil
local function herdr_config_root()
  local configured = vim.env.HERDR_CONFIG_PATH
  if type(configured) == "string" and configured ~= "" and not has_control_bytes(configured) then
    return vim.fn.fnamemodify(configured, ":h")
  end

  local home = vim.env.HOME
  if type(home) ~= "string" or home == "" or has_control_bytes(home) then
    return nil
  end
  return home .. "/.config/herdr"
end

---Session files herdr currently expects to restore, keyed by canonical path.
---Returns nil when herdr's state cannot be read, so pruning fails closed.
---@param dir string
---@return table<string, boolean>|nil
local function referenced_sessions(dir)
  local root = herdr_config_root()
  if not root or vim.fn.isdirectory(root) == 0 then
    return nil
  end

  local files = {}
  for _, path in ipairs(vim.fn.glob(root .. "/session.json", false, true)) do
    files[#files + 1] = path
  end
  for _, path in ipairs(vim.fn.glob(root .. "/sessions/*/session.json", false, true)) do
    files[#files + 1] = path
  end
  if #files == 0 then
    return nil
  end

  local out = {}
  local found = false
  for _, file in ipairs(files) do
    local ok, lines = pcall(vim.fn.readfile, file)
    if ok and type(lines) == "table" then
      local decoded, data = pcall(vim.json.decode, table.concat(lines, "\n"))
      if decoded and type(data) == "table" then
        found = true
        local function walk(node)
          if type(node) ~= "table" then
            return
          end

          local resume = node.agent_resume
          if type(resume) == "table" and type(resume.argv) == "table" then
            local argv = resume.argv
            for i = 1, #argv - 1 do
              if argv[i] == "-S" then
                local real = canonical_file(argv[i + 1])
                if real then
                  local prefix = dir .. "/"
                  if vim.startswith(real, prefix) and not real:sub(#prefix + 1):find("/", 1, true) then
                    out[real] = true
                  end
                end
              end
            end
          end

          for _, value in pairs(node) do
            if type(value) == "table" then
              walk(value)
            end
          end
        end
        walk(data)
      end
    end
  end

  if not found then
    return nil
  end
  return out
end

---Remove stale session files that no live process and no herdr resume point to.
---Old `.tmp.*` files from an interrupted save are removed unconditionally.
---@param dir string
---@param keep string|nil
local function prune_orphans(dir, keep)
  local real_dir = canonical_dir(dir)
  if not real_dir then
    return
  end

  -- A missing or unreadable herdr state means we cannot tell which files are
  -- still needed. Leave everything alone rather than break a pending restore.
  local referenced = referenced_sessions(real_dir)
  if not referenced then
    return
  end

  local keep_real = keep and canonical_file(keep) or nil
  local now = os.time()
  local names = vim.fn.readdir(real_dir)
  if type(names) ~= "table" then
    return
  end

  for _, name in ipairs(names) do
    local path = real_dir .. "/" .. name
    local st = vim.uv.fs_lstat(path)
    if st and st.type == "file" then
      local mtime = type(st.mtime) == "table" and st.mtime.sec or st.mtime
      local age = now - (mtime or now)
      if name:find("%.tmp%.") then
        if age > TMP_MAX_AGE_SECONDS then
          pcall(vim.uv.fs_unlink, path)
        end
      else
        local pid = tonumber(name:match("^nvim%-(%d+)%-%d+%-%d+%.vim$"))
        if pid and pid > 1 then
          local real = canonical_file(path)
          if real and real ~= keep_real and not referenced[real] then
            local alive = false
            local ok, rc = pcall(vim.uv.kill, pid, 0)
            if ok and rc == 0 then
              alive = true
            end
            if not alive and age > ORPHAN_MAX_AGE_SECONDS then
              pcall(vim.uv.fs_unlink, path)
            end
          end
        end
      end
    end
  end
end

---Reuse the -S path herdr passed when this nvim was restored, but only when it
---points into our own directory; never overwrite a user's own -S file.
---@param dir string
---@return string|nil
local function restored_session(dir)
  local argv = vim.v.argv
  for i = 1, #argv - 1 do
    if argv[i] == "-S" then
      local path = argv[i + 1]
      if is_our_session(dir, path) then
        return canonical_file(path)
      end
    end
  end

  return nil
end

---@param dir string
---@return string
local function new_session(dir)
  local stamp = string.format("%d-%06d", os.time(), vim.uv.hrtime() % 1000000)
  return string.format("%s/nvim-%d-%s.vim", dir, vim.fn.getpid(), stamp)
end

---@param nbytes integer
---@return string
local function random_hex(nbytes)
  if vim.uv.random then
    local ok, raw = pcall(vim.uv.random, nbytes)
    if ok and type(raw) == "string" and #raw == nbytes then
      return (raw:gsub(".", function(c)
        return string.format("%02x", string.byte(c))
      end))
    end
  end
  return string.format("%d%06d", vim.fn.getpid(), vim.uv.hrtime() % 1000000)
end

---Write `:mksession` output atomically, with a safe `sessionoptions` set.
---@param path string
---@return boolean
---@return string|nil
local function mksession_to(path)
  if has_control_bytes(path) then
    return false, "bad path"
  end

  local dir = vim.fn.fnamemodify(path, ":h")
  if vim.fn.isdirectory(dir) == 0 then
    return false, "state dir missing"
  end

  local tmp = path .. ".tmp." .. random_hex(8)
  local saved = vim.o.sessionoptions
  vim.o.sessionoptions = table.concat(SAFE_SESSIONOPTIONS, ",")
  local ok, err = pcall(vim.api.nvim_cmd, {
    cmd = "mksession",
    bang = true,
    args = { tmp },
    mods = { silent = true, emsg_silent = true },
    magic = { file = false, bar = false },
  }, {})
  vim.o.sessionoptions = saved

  if not ok then
    pcall(vim.uv.fs_unlink, tmp)
    return false, "mksession: " .. tostring(err)
  end

  local st = vim.uv.fs_lstat(tmp)
  if not st or st.type ~= "file" then
    pcall(vim.uv.fs_unlink, tmp)
    return false, "mksession produced no file"
  end

  if not vim.uv.fs_chmod(tmp, tonumber("600", 8)) then
    pcall(vim.uv.fs_unlink, tmp)
    return false, "chmod failed"
  end

  if not vim.uv.fs_rename(tmp, path) then
    pcall(vim.uv.fs_unlink, tmp)
    return false, "rename failed"
  end

  return true, nil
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
  local called, ok, err = pcall(mksession_to, M._path)
  M._saving = false
  if not called then
    ok, err = false, tostring(ok)
  end

  M._last_save = { ok = ok, reason = err, at = os.time(), path = M._path }
  return ok, err
end

---Check the pane before writing anything. A pane that already belongs to an
---agent (Claude, Codex, ...) must not be claimed by nvim.
---@param bin string
---@param pane string
---@param callback fun(ok: boolean, reason: string|nil)
local function preflight(bin, pane, callback)
  local argv = { bin, "pane", "get", pane }
  local ok = pcall(vim.system, argv, { text = true, timeout = PREFLIGHT_TIMEOUT_MS }, function(obj)
    vim.schedule(function()
      if obj.code ~= 0 then
        local msg = (obj.stderr or ""):gsub("%s+$", "")
        callback(false, "pane get failed" .. (msg ~= "" and (": " .. msg) or ""))
        return
      end

      local decoded, data = pcall(vim.json.decode, obj.stdout or "")
      if not decoded or type(data) ~= "table" then
        callback(false, "pane get: invalid json")
        return
      end

      local info = data.result and data.result.pane
      if type(info) ~= "table" then
        callback(false, "pane get: no pane")
        return
      end

      local agent = info.agent
      local status = info.agent_status
      local session = info.agent_session

      if agent ~= nil and agent ~= "nvim" then
        callback(false, "agent pane: " .. tostring(agent))
        return
      end
      if agent == nil and type(session) == "table" and session.agent ~= nil and session.agent ~= "nvim" then
        callback(false, "agent session: " .. tostring(session.agent))
        return
      end
      -- `unknown` is our own reported state; only working/blocked without an
      -- agent label are treated as someone else's active pane.
      if agent == nil and (status == "working" or status == "blocked") then
        callback(false, "agent status: " .. tostring(status))
        return
      end

      callback(true, nil)
    end)
  end)

  if not ok then
    callback(false, "pane get spawn failed")
  end
end

---@return boolean
local function report()
  if not M._bin or not M._pane or not M._path then
    M._last_report = { ok = false, code = nil, stderr = "not set up", at = os.time() }
    return false
  end

  local sec, usec = vim.uv.gettimeofday()
  local seq = string.format("%d", sec * 1000 + math.floor(usec / 1000))

  -- `unknown` holds the resume slot without claiming an idle/finished agent
  -- state, so starting nvim does not fire agent notifications.
  local argv = {
    M._bin,
    "pane",
    "report-agent",
    M._pane,
    "--source",
    "nvim",
    "--agent",
    "nvim",
    "--state",
    "unknown",
    "--seq",
    seq,
    "--",
    "nvim",
    "-S",
    M._path,
  }

  local ok = pcall(vim.system, argv, { text = true, timeout = REPORT_TIMEOUT_MS }, function(obj)
    vim.schedule(function()
      M._last_report = {
        ok = obj.code == 0,
        code = obj.code,
        stderr = obj.stderr or "",
        at = os.time(),
      }
    end)
  end)

  if not ok then
    M._last_report = { ok = false, code = nil, stderr = "spawn failed", at = os.time() }
    return false
  end
  return true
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

  local dir = session_dir()
  if not dir then
    M._skip_reason = "state dir unavailable"
    return
  end

  local path = restored_session(dir) or new_session(dir)
  prune_orphans(dir, path)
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
    local bin, pane = herdr_context()
    if not bin then
      return
    end
    M._bin, M._pane = bin, pane

    if vim.g.herdr_session_enabled == false then
      M._skip_reason = "disabled"
      return
    end

    preflight(bin, pane, function(ok, reason)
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
