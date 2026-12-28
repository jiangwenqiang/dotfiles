-- Kotlin Language Server provider configuration
--
-- The Mason launcher uses `$JAVA_HOME` when set. Neovim inherits SDKMAN's
-- `current` runtime, which is Java 8 on this machine (needed for Java 8
-- projects), while kotlin-language-server 1.3.13 is compiled for Java 11+
-- (class file 55). Its bundled Kotlin compiler 2.1.0 also rejects Java 25's
-- version string (`IllegalArgumentException: 25.0.5.1` from IntelliJ's
-- JavaVersion parser), so pick the highest installed runtime in 11..21.

local config = require("lsp.jdtls.config")

local MIN_JAVA_VERSION = 11
local MAX_JAVA_VERSION = 21

---@return string?
local function java_home()
  for _, runtime in ipairs(config.get_sdkman_runtimes()) do
    -- get_sdkman_runtimes sorts highest first; Java 8 is named JavaSE-1.8.
    local major = tonumber(runtime.name:match("JavaSE%-(%d+)"))
    if major and major >= MIN_JAVA_VERSION and major <= MAX_JAVA_VERSION then
      return runtime.path
    end
  end
  return nil
end

local java_home_path = java_home()

---Store the KLS index under Neovim's cache instead of the project root.
---
---nvim-lspconfig's default sets `init_options.storagePath` to the project root,
---which leaves `kls_database.db` as an untracked file in every workspace.
---@param params lsp.InitializeParams
---@param client_config vim.lsp.ClientConfig
local function set_storage_path(params, client_config)
  local root = client_config.root_dir or vim.fn.getcwd()
  local storage = vim.fs.joinpath(
    vim.fn.stdpath("cache"),
    "kotlin-language-server",
    vim.fn.sha256(root)
  )
  vim.fn.mkdir(storage, "p")
  params.initializationOptions = params.initializationOptions or {}
  params.initializationOptions.storagePath = storage
end

---Re-apply `settings.kotlin.scripts` after KLS finishes initializing.
---
---KLS 1.3.13 builds its compiler (including the Gradle Kotlin DSL script
---definitions) while handling `initialize`, before Neovim's
---`workspace/didChangeConfiguration` arrives. Updating the configuration later
---flips `ScriptsConfiguration` but does not rebuild the compiler, so the build
---script stays compiled without script templates and every Gradle symbol is
---reported unresolved. Removing and re-adding the workspace folder changes the
---resolved classpaths and makes KLS reinstantiate the compiler with the
---updated script settings.
---@param client vim.lsp.Client
local function refresh_scripts(client)
  local root = client.config.root_dir
  if type(root) ~= "string" or root == "" then
    return
  end
  local folder = { uri = vim.uri_from_fname(root), name = vim.fs.basename(root) }
  vim.defer_fn(function()
    if client:is_stopped() then
      return
    end
    client:notify("workspace/didChangeWorkspaceFolders", {
      event = { added = {}, removed = { folder } },
    })
    vim.defer_fn(function()
      if client:is_stopped() then
        return
      end
      client:notify("workspace/didChangeWorkspaceFolders", {
        event = { added = { folder }, removed = {} },
      })
    end, 500)
  end, 500)
end

return {
  cmd_env = java_home_path and { JAVA_HOME = java_home_path } or nil,
  before_init = set_storage_path,
  on_init = function(client, init_result)
    require("lsp").common_on_init(client, init_result)
    refresh_scripts(client)
  end,
  settings = {
    kotlin = {
      scripts = {
        -- Both off by default in the server. `enabled` gates `.kts` script
        -- analysis and `buildScriptsEnabled` gates Gradle build scripts, so
        -- `build.gradle.kts` has no language features without them.
        enabled = true,
        buildScriptsEnabled = true,
      },
    },
  },
}
