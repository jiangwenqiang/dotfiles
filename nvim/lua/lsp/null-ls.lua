-- null-ls integration: setup, source registration and provider listings.
-- Formatters, linters and code actions share the source lookup/registration
-- pipeline; callers use the formatters/linters/code_actions namespaces.

local M = {}

local Log = require("core.log")

local function find_root_dir()
  local util = require("lspconfig/util")
  local lsp_utils = require("lsp.utils")

  local ts_client = lsp_utils.is_client_active "typescript"
  if ts_client then
    return ts_client.config.root_dir
  end
  local dirname = vim.fn.expand "%:p:h"
  return util.root_pattern "package.json"(dirname)
end

local function from_node_modules(command)
  local root_dir = find_root_dir()

  if not root_dir then
    return nil
  end

  local join_paths = require("utils").join_paths
  return join_paths(root_dir, "node_modules", ".bin", command)
end

local local_providers = {
  prettier = { find = from_node_modules },
  prettierd = { find = from_node_modules },
  prettier_d_slim = { find = from_node_modules },
  eslint_d = { find = from_node_modules },
  eslint = { find = from_node_modules },
  stylelint = { find = from_node_modules },
}

local function find_command(command)
  if local_providers[command] then
    local local_command = local_providers[command].find(command)
    if local_command and vim.fn.executable(local_command) == 1 then
      return local_command
    end
  end

  if command and vim.fn.executable(command) == 1 then
    return command
  end
  return nil
end

local function list_registered_providers_names(filetype)
  local s = require("null-ls.sources")
  local available_sources = s.get_available(filetype)
  local registered = {}
  for _, source in ipairs(available_sources) do
    for method in pairs(source.methods) do
      registered[method] = registered[method] or {}
      table.insert(registered[method], source.name)
    end
  end
  return registered
end

local function list_registered_for(filetype, methods)
  local registered = list_registered_providers_names(filetype)
  local names = {}
  for _, method in ipairs(methods) do
    vim.list_extend(names, registered[method] or {})
  end
  return names
end

local function list_supported_for(filetype, method)
  local s = require("null-ls.sources")
  local supported = s.get_supported(filetype, method)
  table.sort(supported)
  return supported
end

local function register_sources(configs, method)
  local null_ls = require("null-ls")
  local is_registered = require("null-ls.sources").is_registered

  local sources, registered_names = {}, {}

  for _, config in ipairs(configs) do
    local cmd = config.exe or config.command
    local name = config.name or cmd:gsub("-", "_")
    local type = method == null_ls.methods.CODE_ACTION and "code_actions" or null_ls.methods[method]:lower()
    local source = type and null_ls.builtins[type][name]
    Log:debug(string.format("Received request to register [%s] as a %s source", name, type))
    if not source then
      Log:error("Not a valid source: " .. name)
    elseif is_registered { name = source.name or name, method = method } then
      Log:trace(string.format("Skipping registering [%s] more than once", name))
    else
      local command = find_command(source._opts.command) or source._opts.command

      -- treat `args` as `extra_args` for backwards compatibility. Can otherwise use `generator_opts.args`
      local compat_opts = vim.deepcopy(config)
      if config.args then
        compat_opts.extra_args = config.args or config.extra_args
        compat_opts.args = nil
      end

      local opts = vim.tbl_deep_extend("keep", { command = command }, compat_opts)
      Log:debug("Registering source " .. name)
      Log:trace(vim.inspect(opts))
      table.insert(sources, source.with(opts))
      vim.list_extend(registered_names, { source.name })
    end
  end

  if #sources > 0 then
    null_ls.register { sources = sources }
  end
  return registered_names
end

local function setup_sources(configs, method, label)
  if vim.tbl_isempty(configs) then
    return
  end

  local registered = register_sources(configs, method)
  if #registered > 0 then
    Log:debug("Registered the following " .. label .. ": " .. unpack(registered))
  end
end

M.formatters = {
  list_registered = function(filetype)
    local methods = require("null-ls").methods
    return list_registered_for(filetype, { methods.FORMATTING })
  end,
  list_supported = function(filetype)
    return list_supported_for(filetype, "formatting")
  end,
  setup = function(formatter_configs)
    setup_sources(formatter_configs, require("null-ls").methods.FORMATTING, "formatters")
  end,
}

M.linters = {
  list_registered = function(filetype)
    local methods = require("null-ls").methods
    return list_registered_for(filetype, {
      methods.DIAGNOSTICS,
      methods.DIAGNOSTICS_ON_OPEN,
      methods.DIAGNOSTICS_ON_SAVE,
    })
  end,
  list_supported = function(filetype)
    return list_supported_for(filetype, "diagnostics")
  end,
  setup = function(linter_configs)
    setup_sources(linter_configs, require("null-ls").methods.DIAGNOSTICS, "linters")
  end,
}

M.code_actions = {
  list_registered = function(filetype)
    local methods = require("null-ls").methods
    return list_registered_for(filetype, { methods.CODE_ACTION })
  end,
  setup = function(actions_configs)
    setup_sources(actions_configs, require("null-ls").methods.CODE_ACTION, "action-handlers")
  end,
}

function M.setup()
  local status_ok, null_ls = pcall(require, "null-ls")
  if not status_ok then
    Log:error "Missing null-ls dependency"
    return
  end

  local default_opts = require("lsp").get_common_opts()
  null_ls.setup(vim.tbl_deep_extend("force", default_opts, cfg.lsp.null_ls.setup))
end

return M
