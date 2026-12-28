local util = require("core.herdr.util")

local M = {}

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
  if type(tmp) == "string" and tmp ~= "" and not util.has_control_bytes(tmp) then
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
---@param opts { started_with_stdin: boolean|nil }|nil
---@return boolean
---@return string|nil
function M.is_transient(opts)
  if type(opts) == "table" and opts.started_with_stdin then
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

return M
