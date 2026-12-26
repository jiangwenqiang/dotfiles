local util = require("core.herdr.util")

local M = {}

local SESSION_DIR = "herdr"

---Directory for this instance's session files, created if missing.
---@return string|nil
function M.session_dir()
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
function M.canonical_file(path)
  if type(path) ~= "string" or path == "" or util.has_control_bytes(path) then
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
  if type(real) ~= "string" or real == "" or util.has_control_bytes(real) then
    return nil
  end
  return real
end

---@param dir string
---@return string|nil
function M.canonical_dir(dir)
  if type(dir) ~= "string" or dir == "" or util.has_control_bytes(dir) then
    return nil
  end

  local real = vim.uv.fs_realpath(dir)
  if type(real) ~= "string" or real == "" or util.has_control_bytes(real) then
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
function M.is_our_session(dir, path)
  local real_dir = M.canonical_dir(dir)
  local real_path = M.canonical_file(path)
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

---Reuse the -S path herdr passed when this nvim was restored, but only when it
---points into our own directory; never overwrite a user's own -S file.
---@param dir string
---@return string|nil
function M.restored_session(dir)
  local argv = vim.v.argv
  for i = 1, #argv - 1 do
    if argv[i] == "-S" then
      local path = argv[i + 1]
      if M.is_our_session(dir, path) then
        return M.canonical_file(path)
      end
    end
  end

  return nil
end

---@param dir string
---@return string
function M.new_session(dir)
  local stamp = string.format("%d-%06d", os.time(), vim.uv.hrtime() % 1000000)
  return string.format("%s/nvim-%d-%s.vim", dir, vim.fn.getpid(), stamp)
end

return M
