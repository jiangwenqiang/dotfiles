local M = {}

local Log = require("core.log")
local filetypes = require("lsp.filetypes")
local mason_lspconfig = require("mason-lspconfig")
local mason_registry = require("mason-registry")

---Servers already handed to `vim.lsp.config()` + `vim.lsp.enable()`.
---@type table<string, boolean>
local enabled = {}

---Servers with an install currently in flight.
---@type table<string, boolean>
local installing = {}

local did_setup = false
local waiting_for_registry = false
local warned_registry = false

---Mason's package metadata is downloaded on a fresh setup. Until that finishes the
---mason-lspconfig mapping is empty, and "not in the mapping" means "not known yet",
---not "this server has no Mason package".
---@return boolean
local function registry_ready()
  local ok, mappings = pcall(mason_lspconfig.get_mappings)
  return ok and mappings ~= nil and next(mappings.lspconfig_to_package or {}) ~= nil
end

---Resolve the configuration for a server by merging with the default config
---@param server_name string
---@param user_config table? Optional user configuration
---@return table
local function resolve_config(server_name, user_config)
  local defaults = {
    on_attach = require("lsp").common_on_attach,
    on_init = require("lsp").common_on_init,
    on_exit = require("lsp").common_on_exit,
    capabilities = require("lsp").common_capabilities(),
  }

  -- Custom configuration (if available)
  local has_custom_provider, custom_config = pcall(require, "lsp/providers/" .. server_name)
  if has_custom_provider then
    defaults = vim.tbl_deep_extend("force", defaults, custom_config)
  elseif #vim.api.nvim_get_runtime_file("lua/lsp/providers/" .. server_name .. ".lua", false) > 0 then
    -- The provider exists but failed to load. Providers do real work at require time
    -- (jdtls, for one, errors when there is no Java 25 runtime), and swallowing that
    -- would resurface as a confusing "executable not found" much later.
    Log:error(string.format("Failed to load lsp/providers/%s: %s", server_name, custom_config))
    vim.notify(
      string.format("Failed to load [%s] provider: %s", server_name, custom_config),
      vim.log.levels.ERROR
    )
  end

  -- Merge user config
  return vim.tbl_deep_extend("force", defaults, user_config or {})
end

---The mason package that ships this server, if there is one.
---@param server_name string
---@return string?
local function package_name(server_name)
  return mason_lspconfig.get_mappings().lspconfig_to_package[server_name]
end

---Is this a server the automatic machinery may enable and install?
---
---Only mason-shipped servers are, which is the boundary this config has always drawn:
---mason-lspconfig's `automatic_enable` iterates `lspconfig_to_package` and nothing else.
---Of the 392 servers nvim-lspconfig defines, 112 have no package here. Taking "no package"
---to mean "installed" attaches every one of them to every buffer of any filetype it
---declares. Most die on a missing executable, but a few do not -- `gitlab_duo` is `npx`,
---`turtle_ls` is `node`, `tvm_ffi_navigator` is `python` -- and those really do get
---spawned. Enabling a server mason does not ship is a deliberate act, not a default.
---@param server_name string
---@return boolean
function M.is_managed(server_name)
  return package_name(server_name) ~= nil
end

---Servers that may be pinned outside Mason through user config. jdtls is pinned
---when `cfg.lsp.jdtls.version` is set: Mason's 1.64.0 package URL returns 404, and
---1.64.0 registers `JavaSE/compact*` execution environments (m2e-core#2273).
---Without a pin jdtls goes through Mason like any other managed server. Entries
---are still gated by the whitelist and mason mapping above.
---@type table<string, { version: fun(): string?, is_installed: fun(version: string): boolean, install: fun(version: string, done: fun(ok: boolean, err?: string)) }>
local pinned_installs = {
  jdtls = {
    version = function()
      return require("lsp.jdtls.config").get_pinned_version()
    end,
    is_installed = function(version)
      local config = require("lsp.jdtls.config")
      return config.is_installed(config.pinned_root(version))
    end,
    install = function(version, done)
      require("lsp.jdtls.install").install(version, done)
    end,
  },
}

---Resolve the pin for a server, or nil when it should use Mason.
---@param server_name string
---@return { is_installed: fun(version: string): boolean, install: fun(version: string, done: fun(ok: boolean, err?: string)) }?, string?
local function pinned_entry(server_name)
  local entry = pinned_installs[server_name]
  if not entry then
    return nil, nil
  end
  local version = entry.version()
  if not version then
    return nil, nil
  end
  return entry, version
end

---Has mason already installed this server? Unmanaged servers are never installed.
---@param server_name string
---@return boolean
function M.is_installed(server_name)
  local pkg_name = package_name(server_name)
  if not pkg_name then
    return false
  end
  local pinned, version = pinned_entry(server_name)
  if pinned then
    return pinned.is_installed(version)
  end
  local ok, installed = pcall(mason_registry.is_installed, pkg_name)
  return ok and installed
end

---Normalized user override for a whitelisted server. Control fields are not forwarded to
---vim.lsp.config.
---@param server_name string
---@return table
local function server_options(server_name)
  local entry = (cfg.lsp.servers or {})[server_name]
  if type(entry) ~= "table" then
    return {}
  end
  local opts = vim.deepcopy(entry)
  opts.enabled = nil
  opts.filetypes = nil
  return opts
end

---Hand a server to Neovim, which then attaches it to matching buffers by itself.
---@param server_name string
---@param effective_filetypes string[]
local function activate(server_name, effective_filetypes)
  if enabled[server_name] then
    return
  end

  local config = resolve_config(server_name, server_options(server_name))
  if #effective_filetypes ~= #filetypes.declared(server_name) then
    -- The user trimmed something. `vim.lsp.config()` replaces array values instead of
    -- merging them, so this replaces the whole list rather than patching it.
    config.filetypes = effective_filetypes
  end

  local ok, err = pcall(vim.lsp.config, server_name, config)
  if ok then
    ok, err = pcall(vim.lsp.enable, server_name)
  end
  if not ok then
    Log:error(string.format("Failed to enable %s: %s", server_name, err))
    vim.notify(string.format("Failed to enable [%s]: %s", server_name, err), vim.log.levels.ERROR)
    return
  end

  enabled[server_name] = true
  Log:debug("Enabled " .. server_name)
end

---Install a server, then enable it.
---@param server_name string
local function install(server_name)
  if enabled[server_name] or installing[server_name] then
    return
  end

  local pinned, version = pinned_entry(server_name)
  if pinned then
    installing[server_name] = true
    Log:debug("Automatic server installation triggered for " .. server_name)
    vim.notify_once(string.format("Installing [%s]...", server_name), vim.log.levels.INFO)
    pinned.install(version, function(ok, err)
      vim.schedule(function()
        installing[server_name] = nil
        if not ok then
          Log:error(string.format("Failed to install %s: %s", server_name, err or "unknown error"))
          vim.notify(
            string.format("Failed to install [%s]: %s", server_name, err or "unknown error"),
            vim.log.levels.ERROR
          )
          return
        end
        vim.notify_once(string.format("Installation complete for [%s]", server_name), vim.log.levels.INFO)
        activate(server_name, filetypes.effective(server_name))
      end)
    end)
    return
  end

  local pkg_name = package_name(server_name)
  if not pkg_name then
    vim.notify(
      string.format("[%s] is not installed and mason has no package for it", server_name),
      vim.log.levels.WARN
    )
    return
  end

  local ok, package = pcall(mason_registry.get_package, pkg_name)
  if not ok then
    vim.notify(
      string.format("Cannot install [%s]: mason has no package named %s", server_name, pkg_name),
      vim.log.levels.ERROR
    )
    return
  end

  installing[server_name] = true
  Log:debug("Automatic server installation triggered for " .. server_name)
  vim.notify_once(string.format("Installing [%s]...", server_name), vim.log.levels.INFO)

  package:install():once("closed", function()
    vim.schedule(function()
      installing[server_name] = nil
      if not package:is_installed() then
        vim.notify(
          string.format("Failed to install [%s], see :MasonLog", server_name),
          vim.log.levels.ERROR
        )
        return
      end
      vim.notify_once(string.format("Installation complete for [%s]", server_name), vim.log.levels.INFO)
      -- Recomputed rather than reused: the configuration may have moved on meanwhile.
      activate(server_name, filetypes.effective(server_name))
    end)
  end)
end

---Defer setup until Mason's registry has package metadata. The registry refresh can
---already be in flight (mason.nvim's build step or mason-lspconfig.setup); refresh()
---joins an existing update rather than starting a second one. On failure, keep the
---update:success listener so a later :MasonUpdate or retry can finish setup.
local function wait_for_registry()
  if waiting_for_registry then
    return
  end
  waiting_for_registry = true

  mason_registry:on("update:success", function()
    vim.schedule(M.setup)
  end)

  mason_registry.refresh(function(ok)
    vim.schedule(function()
      if not ok and not warned_registry and not did_setup then
        warned_registry = true
        Log:warn "Mason registry unavailable; language server setup is deferred"
        vim.notify(
          "cfg.lsp: Mason registry unavailable; language server setup will continue after it loads",
          vim.log.levels.WARN
        )
      end
      M.setup()
    end)
  end)
end

---Enable every installed server with non-empty effective filetypes (built-in whitelist,
---overrides and skipped_filetypes applied), and arrange for the others to be installed the
---first time a file of one of those filetypes is opened.
function M.setup()
  if did_setup or vim.g.vscode then
    return
  end

  if not registry_ready() then
    wait_for_registry()
    return
  end

  did_setup = true

  -- Draw the boundary before anything reads the mapping: servers mason does not ship take
  -- no part in it. See `M.is_managed`.
  filetypes.in_scope = M.is_managed
  filetypes.reset()

  for _, complaint in ipairs(filetypes.validate()) do
    vim.notify("cfg.lsp" .. complaint, vim.log.levels.WARN)
  end

  ---Servers that are not installed yet, grouped by the filetype that would need them.
  ---@type table<string, string[]>
  local pending = {}

  for _, server_name in ipairs(filetypes.servers()) do
    -- Out of scope and trimmed-out servers both come back with no effective filetype, so
    -- neither can be queued for an install that would never happen.
    local effective = filetypes.effective(server_name)
    if #effective > 0 then
      if M.is_installed(server_name) then
        activate(server_name, effective)
      else
        for _, ft in ipairs(effective) do
          pending[ft] = pending[ft] or {}
          table.insert(pending[ft], server_name)
        end
      end
    end
  end

  if next(pending) == nil then
    return
  end

  -- Installing waits for a file of that type to actually be opened, which is what makes
  -- trimming a server out of a filetype mean it never gets installed either.
  vim.api.nvim_create_autocmd("FileType", {
    group = vim.api.nvim_create_augroup("NvimLspAutomaticInstall", { clear = true }),
    callback = function(args)
      for _, server_name in ipairs(pending[args.match] or {}) do
        install(server_name)
      end
    end,
  })

  -- Setup may have been deferred until after a file was already opened; that buffer's
  -- FileType event has passed, so trigger its pending servers directly. The FileType
  -- autocmd above still covers every buffer opened later.
  for _, bufnr in ipairs(vim.api.nvim_list_bufs()) do
    local ft = vim.bo[bufnr].filetype
    if vim.api.nvim_buf_is_loaded(bufnr) and ft ~= "" then
      for _, server_name in ipairs(pending[ft] or {}) do
        install(server_name)
      end
    end
  end
end

return M
