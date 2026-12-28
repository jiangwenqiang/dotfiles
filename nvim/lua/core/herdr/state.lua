local util = require("core.herdr.util")
local paths = require("core.herdr.paths")

local M = {}

---Directory that holds herdr's `session.json` and named sessions.
---@return string|nil
function M.config_root()
  local configured = vim.env.HERDR_CONFIG_PATH
  if type(configured) == "string" and configured ~= "" and not util.has_control_bytes(configured) then
    return vim.fn.fnamemodify(configured, ":h")
  end

  local home = vim.env.HOME
  if type(home) ~= "string" or home == "" or util.has_control_bytes(home) then
    return nil
  end
  return home .. "/.config/herdr"
end

---Session files herdr currently expects to restore, keyed by canonical path.
---Returns nil when herdr's state cannot be read, so pruning fails closed.
---@param dir string
---@return table<string, boolean>|nil
function M.referenced_sessions(dir)
  local root = M.config_root()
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
                local real = paths.canonical_file(argv[i + 1])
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

return M
