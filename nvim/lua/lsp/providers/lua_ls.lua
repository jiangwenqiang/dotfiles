local workspace_packages = {
  "plenary.nvim",
  "telescope.nvim",
  "nvim-treesitter",
  "LuaSnip",
  "which-key.nvim",
}

---@return string[]
local function package_lua_dirs()
  local dirs, seen = {}, {}
  local function add(path)
    if path and not seen[path] and vim.fn.isdirectory(path) == 1 then
      seen[path] = true
      table.insert(dirs, path)
    end
  end

  for _, path in ipairs(vim.api.nvim__get_runtime({ "lua" }, true, { is_lua = true })) do
    for _, pack in ipairs(workspace_packages) do
      if path:find(pack, 1, true) then
        add(path)
      end
    end
  end

  -- Lazy-loaded plugins are not on the runtimepath until loaded; look them up
  -- in the lazy config so their types are available before that.
  local ok, lazy = pcall(require, "lazy.core.config")
  if ok then
    for _, pack in ipairs(workspace_packages) do
      local plugin = lazy.plugins[pack]
      if plugin and plugin.dir then
        add(plugin.dir .. "/lua")
      end
    end
  end

  return dirs
end

local default_workspace = {
  library = vim.list_extend({
    vim.fn.expand "$VIMRUNTIME",
    get_base_dir(),
    require("neodev.config").types(),
    "${3rd}/busted/library",
    "${3rd}/luassert/library",
    "${3rd}/luv/library",
  }, package_lua_dirs()),

  maxPreload = 5000,
  preloadFileSize = 10000,
}

local opts = {
  settings = {
    Lua = {
      telemetry = { enable = false },
      runtime = {
        version = "LuaJIT",
        special = {
          reload = "require",
        },
      },
      diagnostics = {
        globals = { "vim", "cfg", "reload" },
      },
      workspace = default_workspace,
    },
  },
}

return opts
