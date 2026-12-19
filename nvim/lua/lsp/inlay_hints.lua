-- LSP inlay hints helpers
-- Registers a buffer-local toggle on LSP attach and lets providers enable hints

local M = {}

--- Enable inlay hints for a buffer.
--- @param bufnr integer
function M.enable(bufnr)
  vim.lsp.inlay_hint.enable(true, { bufnr = bufnr })
end

--- Register the inlay hint toggle mapping for an LSP buffer.
--- Callers own the support check: `common_on_attach` calls this when
--- `client:supports_method` is true, while the jdtls provider calls it explicitly
--- because JDT LS registers `textDocument/inlayHint` only after initialize.
--- @param bufnr integer
function M.setup(bufnr)
  vim.keymap.set("n", "<leader>lh", function()
    M.toggle(bufnr)
  end, {
    buffer = bufnr,
    desc = "Toggle Inlay Hints",
  })
end

--- Toggle inlay hints for a buffer (defaults to the current buffer).
--- @param bufnr integer?
function M.toggle(bufnr)
  bufnr = bufnr or vim.api.nvim_get_current_buf()
  local enabled = vim.lsp.inlay_hint.is_enabled({ bufnr = bufnr })
  vim.lsp.inlay_hint.enable(not enabled, { bufnr = bufnr })
end

return M
