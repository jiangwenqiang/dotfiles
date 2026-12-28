-- home_assistant is intentionally absent: it declares `yaml`, so opening any
-- YAML file auto-installs and starts it, and without a Home Assistant URL and
-- token configured it spams errors on every YAML buffer.
--
-- ltex_plus and textlsp are intentionally absent: both declare `text`, so
-- opening any .txt file (Claude Code's ctrl+o v, for example) auto-installs and
-- starts them. They need Java 17+/21, while the default `java` here is 8.
local servers = {
  autotools_ls = {},
  bashls = {},
  clangd = {},
  cssls = {},
  gh_actions_ls = {},
  html = {},
  jdtls = {},
  jsonls = {},
  kotlin_language_server = {},
  lemminx = {},
  lua_ls = {},
  oxlint = {},
  postgres_lsp = {},
  rust_analyzer = {},
  shuck = {},
  sqruff = {},
  tailwindcss = {},
  -- Native TypeScript 7 LSP; typescript-language-server (ts_ls) only supports TS 6 and older.
  tsc = {},
  vimls = {},
  yamlls = {},
  zizmor = {},
}

local skipped_filetypes = { "markdown", "rst", "plaintext", "toml", "proto" }

local join_paths = require("utils").join_paths

return {
  ---@usage Built-in server whitelist. Only these mason-managed servers may be enabled and
  ---installed. nvim/config.lua overrides entries here and may disable a whitelisted server
  ---with `cfg.lsp.servers.<name> = false` or `{ enabled = false }`; it does not maintain the list.
  servers = servers,
  ---@usage Pin jdtls to an Eclipse milestone version (e.g. "1.63.0") installed under
  ---~/.local/opt/jdtls/<version>. Leave `version` unset to let Mason manage jdtls.
  ---`lombok_version` accepts "latest" (Maven Central), a version such as "1.18.48",
  ---or "nightly".
  jdtls = { lombok_version = "latest" },
  ---@deprecated use vim.diagnostic.config({ ... }) instead
  diagnostics = {},
  document_highlight = false,
  code_lens_refresh = true,
  on_attach_callback = nil,
  on_init_callback = nil,
  ---Request context shared by grr (lsp.locations.references) and the jdtls
  ---references prefetch. Both fill the same lsp.cache entry (the cache key
  ---does not include params), so they must use the same context; otherwise a
  ---prefetch with a different context is served to grr.
  references_context = { includeDeclaration = false },
  automatic_configuration = {
    ---@usage list of filetypes that the automatic installer will skip
    skipped_filetypes = skipped_filetypes,
  },
  buffer_mappings = {
    -- `:help lsp-defaults` keys are canonical. Custom implementations override
    -- the same key buffer-locally on LspAttach; never bind a bare `gr` prefix
    -- or add a second key for an action with an official default.
    normal_mode = {
      ["K"] = {
        rhs = "<cmd>lua vim.lsp.buf.hover({ border = 'rounded' })<cr>",
        opts = { desc = "Show hover" },
      },
      ["gd"] = {
        rhs = function()
          require("lsp.locations").definitions()
        end,
        opts = { desc = "Goto definition" },
      },
      ["gD"] = {
        rhs = function()
          require("lsp.locations").declarations()
        end,
        opts = { desc = "Goto Declaration" },
      },
      ["gra"] = {
        rhs = function()
          require("lsp.code-action").default()
        end,
        opts = { desc = "Code action" },
      },
      ["grt"] = {
        rhs = function()
          require("lsp.locations").type_definitions()
        end,
        opts = { desc = "Goto type definition" },
      },
      ["grr"] = {
        rhs = function()
          require("lsp.locations").references({
            include_current_line = true,
          })
        end,
        opts = { desc = "Goto references" },
      },
      ["gri"] = {
        rhs = function()
          require("lsp.locations").implementations()
        end,
        opts = { desc = "Goto Implementation" },
      },
      ["gO"] = {
        rhs = function()
          require("lsp.symbols").document()
        end,
        opts = { desc = "Document Symbols" },
      },
      ["gs"] = {
        rhs = "<cmd>lua vim.lsp.buf.signature_help({ border = 'rounded' })<cr>",
        opts = { desc = "show signature help" },
      },
      ["gL"] = {
        rhs = function()
          local float = vim.diagnostic.config().float

          if float then
            local config = type(float) == "table" and float or {}
            config.scope = "line"

            vim.diagnostic.open_float(config)
          end
        end,
        opts = { desc = "Show line diagnostics" },
      },
    },
    insert_mode = {},
    visual_mode = {
      ["gra"] = {
        rhs = function()
          require("lsp.code-action").default()
        end,
        opts = { desc = "Code action" },
      },
    },
  },
  buffer_options = {
    --- enable completion triggered by <c-x><c-o>
    omnifunc = "v:lua.vim.lsp.omnifunc",
    --- use gq for formatting
    formatexpr = "v:lua.vim.lsp.formatexpr(#{timeout_ms:500})",
  },
  ---@usage settings handed straight to `require("mason-lspconfig").setup()`
  installer = {
    setup = {
      ---@usage nothing is installed ahead of time — a server is installed the first time a
      ---file of one of its filetypes is opened. See lsp/manager.lua
      ensure_installed = {},
      ---@usage mason-lspconfig would otherwise enable every installed server it knows about.
      ---Enabling is driven by lsp/filetypes.lua instead, so it has to be off.
      automatic_enable = false,
    },
  },
  nlsp_settings = {
    setup = {
      config_home = join_paths(get_config_dir(), "lsp-settings"),
      -- set to false to overwrite schemastore.nvim
      append_default_schemas = true,
      ignored_servers = {},
      loader = "json",
    },
  },
  null_ls = {
    setup = {
      debug = false,
    },
    config = {},
  },
  ---@deprecated use `cfg.lsp.servers.<name> = { enabled = false }` instead
  override = {},
  ---@deprecated use cfg.lsp.installer.setup.automatic_installation instead
  automatic_servers_installation = nil,
}
