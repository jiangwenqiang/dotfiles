local M = {}

function M.config()
  cfg.builtin.project = {
    ---@usage set to false to disable project.nvim.
    --- This is on by default since it's currently the expected behavior.
    active = true,

    on_config_done = nil,

    ---@usage set to true to disable setting the current-woriking directory
    --- Manual mode doesn't automatically change your root directory, so you have
    --- the option to manually do so using `:ProjectRoot` command.
    manual_mode = false,

    ---@usage Methods of detecting the root directory
    --- Allowed values: **"lsp"** uses the native neovim lsp
    --- **"pattern"** uses vim-rooter like glob pattern matching. Here
    --- order matters: if one is not detected, the other is used as fallback. You
    --- can also delete or rearangne the detection methods.
    -- detection_methods = { "lsp", "pattern" }, -- NOTE: lsp detection will get annoying with multiple langs in one project
    detection_methods = { "pattern" },

    -- All the patterns used to detect root dir, when **"pattern"** is in
    -- detection_methods
    patterns = { ".git", "_darcs", ".hg", ".bzr", ".svn", "Makefile", "package.json", "pom.xml" },

    -- Table of lsp clients to ignore by name
    -- eg: { "efm", ... }
    ignore_lsp = {},

    -- Don't calculate root dir on specific directories
    -- Ex: { "~/.cargo/*", ... }
    exclude_dirs = {},

    -- Show hidden files in telescope
    show_hidden = false,

    -- When set to false, you will get a message when project.nvim changes your
    -- directory.
    silent_chdir = true,

    -- What scope to change the directory, valid options are
    -- * global (default)
    -- * tab
    -- * win
    scope_chdir = "global",

    ---@type string
    ---@usage path to store the project history for use in telescope
    datapath = get_cache_dir(),
  }
end

--- Find the nearest ancestor that is both a git repository and a Maven project.
--- project.nvim's pattern detection stops at the nearest directory containing any
--- single marker, which in a multi-module Maven repo is the module's own pom.xml.
--- A directory carrying both `.git` and `pom.xml` is the repository root, so treat
--- it as authoritative and ignore module poms below it.
---@param start_dir string
---@return string|nil
local function find_git_maven_root(start_dir)
  local dir = start_dir
  while dir and dir ~= "" do
    local has_git = vim.fn.filereadable(dir .. "/.git") == 1 or vim.fn.isdirectory(dir .. "/.git") == 1
    if has_git and vim.fn.filereadable(dir .. "/pom.xml") == 1 then
      return dir
    end
    local parent = vim.fs.dirname(dir)
    if not parent or parent == dir then
      return nil
    end
    dir = parent
  end
end

--- project.nvim has no way to require two markers in the same directory, so wrap
--- its pattern finder: try the `.git` + `pom.xml` root first, then fall back to the
--- stock nearest-pattern search for standalone Maven projects and other patterns.
local function wrap_pattern_detection()
  local project = require("project_nvim.project")
  if project._git_maven_root_wrapped then
    return
  end
  local find_pattern_root = project.find_pattern_root
  project.find_pattern_root = function()
    local locked = find_git_maven_root(vim.fn.expand("%:p:h", true))
    if locked then
      return locked, "pattern .git+pom.xml"
    end
    return find_pattern_root()
  end
  project._git_maven_root_wrapped = true
end

function M.setup()
  local status_ok, project = pcall(require, "project_nvim")
  if not status_ok then
    return
  end

  project.setup(cfg.builtin.project)
  wrap_pattern_detection()
  if cfg.builtin.project.on_config_done then
    cfg.builtin.project.on_config_done(project)
  end
end

return M
