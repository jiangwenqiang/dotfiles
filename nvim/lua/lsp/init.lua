local M = {}
local Log = require("core.log")
local autocmds = require("core.autocmds")

-- Compatibility shim for LSP servers that omit both `result` and `error` on a
-- response. JSON-RPC requires one of them, and Neovim 0.13 rejects the message
-- with INVALID_SERVER_MESSAGE before the request callback can run. JDT LS does
-- this when its handler returns Java `null` and the serializer drops the field,
-- e.g. textDocument/typeDefinition on a method name.
--
-- Treat such a response as `result: null` so callers receive an empty result
-- instead of a protocol error and a stuck in-flight request.
local rpc_response_installed = false

---@param client vim.lsp.rpc.Client
---@return vim.lsp.rpc.Client
local function wrap_rpc_response_client(client)
  local handle_body = client.handle_body
  if type(handle_body) ~= "function" then
    return client
  end

  client.handle_body = function(self, body)
    -- Fast path: notifications and server requests always carry "method";
    -- well-formed responses carry "result" or "error". Only the malformed
    -- response missing all three needs decoding.
    if
      type(body) == "string"
      and not body:find('"method"', 1, true)
      and not body:find('"result"', 1, true)
      and not body:find('"error"', 1, true)
    then
      local ok, decoded = pcall(vim.json.decode, body)
      if
        ok
        and type(decoded) == "table"
        and decoded.method == nil
        and decoded.error == nil
        and decoded.result == nil
        and (type(decoded.id) == "number" or type(decoded.id) == "string")
      then
        decoded.result = vim.NIL
        body = vim.json.encode(decoded)
      end
    end
    return handle_body(self, body)
  end

  return client
end

local function install_rpc_response_shim()
  if rpc_response_installed then
    return
  end
  rpc_response_installed = true
  local original_start = vim.lsp.rpc.start
  vim.lsp.rpc.start = function(cmd, dispatchers, extra_spawn_params)
    return wrap_rpc_response_client(original_start(cmd, dispatchers, extra_spawn_params))
  end
end

local function add_lsp_buffer_options(bufnr)
  for k, v in pairs(cfg.lsp.buffer_options) do
    vim.api.nvim_set_option_value(k, v, { buf = bufnr })
  end
end

local function add_lsp_buffer_keybindings(bufnr)
  local mappings = {
    normal_mode = "n",
    insert_mode = "i",
    visual_mode = "v",
  }

  for mode_name, mode_char in pairs(mappings) do
    for key, mapping in pairs(cfg.lsp.buffer_mappings[mode_name]) do
      local opts = vim.tbl_extend("force", {
        buffer = bufnr,
        noremap = true,
        silent = true,
      }, mapping.opts or {})
      vim.keymap.set(mode_char, key, mapping.rhs, opts)
    end
  end
end

function M.common_capabilities()
  local status_ok, cmp_nvim_lsp = pcall(require, "cmp_nvim_lsp")
  if status_ok then
    return cmp_nvim_lsp.default_capabilities()
  end

  local capabilities = vim.lsp.protocol.make_client_capabilities()
  capabilities.textDocument.completion.completionItem.snippetSupport = true
  capabilities.textDocument.completion.completionItem.resolveSupport = {
    properties = {
      "documentation",
      "detail",
      "additionalTextEdits",
    },
  }

  return capabilities
end

function M.common_on_exit(_, _)
  if cfg.lsp.document_highlight then
    autocmds.clear_augroup "lsp_document_highlight"
  end
  if cfg.lsp.code_lens_refresh then
    autocmds.clear_augroup "lsp_code_lens_refresh"
  end
end

function M.common_on_init(client, bufnr)
  if cfg.lsp.on_init_callback then
    cfg.lsp.on_init_callback(client, bufnr)
    Log:debug "Called lsp.on_init_callback"
    return
  end
end

function M.common_on_attach(client, bufnr)
  if cfg.lsp.on_attach_callback then
    cfg.lsp.on_attach_callback(client, bufnr)
    Log:debug "Called lsp.on_attach_callback"
  end
  local lu = require("lsp.utils")
  if cfg.lsp.document_highlight then
    lu.setup_document_highlight(client, bufnr)
  end
  if cfg.lsp.code_lens_refresh then
    lu.setup_codelens_refresh(client, bufnr)
  end
  add_lsp_buffer_keybindings(bufnr)
  add_lsp_buffer_options(bufnr)
  -- Servers advertising inlayHint statically get the toggle here. Servers that
  -- register it dynamically (jdtls) are handled in their provider's on_attach.
  if client:supports_method("textDocument/inlayHint", bufnr) then
    lu.setup_inlay_hints(bufnr)
  end
  lu.setup_document_symbols(client, bufnr)
end

function M.get_common_opts()
  return {
    on_attach = M.common_on_attach,
    on_init = M.common_on_init,
    on_exit = M.common_on_exit,
    capabilities = M.common_capabilities(),
  }
end

function M.setup()
  Log:debug "Setting up LSP support"
  install_rpc_response_shim()

  -- load nvim-lspconfig
  local lsp_status_ok, _ = pcall(require, "lspconfig")
  if not lsp_status_ok then
    return
  end

  if cfg.use_icons then
    for _, sign in ipairs(vim.tbl_get(vim.diagnostic.config(), "signs", "values") or {}) do
      vim.fn.sign_define(sign.name, { texthl = sign.name, text = sign.text, numhl = sign.name })
    end
  end

  -- Enable the servers the user has left in place, and queue the rest for installation
  -- the first time a file of one of their filetypes is opened.
  require("lsp.manager").setup()

  pcall(function()
    require("nlspsettings").setup(cfg.lsp.nlsp_settings.setup)
  end)

  require("lsp.null-ls").setup()

  autocmds.configure_format_on_save()

  -- Enable rounded borders in :LspInfo window.
  require("lspconfig.ui.windows").default_options.border = "rounded"
end

return M
