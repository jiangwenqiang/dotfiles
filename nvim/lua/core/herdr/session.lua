local util = require("core.herdr.util")
local paths = require("core.herdr.paths")
local state = require("core.herdr.state")

local M = {}

local ORPHAN_MAX_AGE_SECONDS = 7 * 24 * 60 * 60
local TMP_MAX_AGE_SECONDS = 60 * 60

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

---Remove stale session files that no live process and no herdr resume point to.
---Old `.tmp.*` files from an interrupted save are removed unconditionally.
---@param dir string
---@param keep string|nil
function M.prune_orphans(dir, keep)
  local real_dir = paths.canonical_dir(dir)
  if not real_dir then
    return
  end

  -- A missing or unreadable herdr state means we cannot tell which files are
  -- still needed. Leave everything alone rather than break a pending restore.
  local referenced = state.referenced_sessions(real_dir)
  if not referenced then
    return
  end

  local keep_real = keep and paths.canonical_file(keep) or nil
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
          local real = paths.canonical_file(path)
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

---Write `:mksession` output atomically, with a safe `sessionoptions` set.
---@param path string
---@return boolean
---@return string|nil
function M.write(path)
  if util.has_control_bytes(path) then
    return false, "bad path"
  end

  local dir = vim.fn.fnamemodify(path, ":h")
  if vim.fn.isdirectory(dir) == 0 then
    return false, "state dir missing"
  end

  local tmp = path .. ".tmp." .. util.random_hex(8)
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

return M
