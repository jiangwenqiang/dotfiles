-- JDTLS inlay hints setup
-- Enables inlay hints for Java buffers and provides a toggle for the current buffer

local M = {}

--- Enable inlay hints for a Java buffer.
--- JDT LS registers `textDocument/inlayHint` dynamically after initialize, so
--- `client:supports_method` is still false when `on_attach` runs.
--- @param bufnr integer
function M.setup(bufnr)
    vim.lsp.inlay_hint.enable(true, { bufnr = bufnr })
end

--- Toggle inlay hints for the current buffer.
function M.toggle()
    local bufnr = vim.api.nvim_get_current_buf()
    local enabled = vim.lsp.inlay_hint.is_enabled({ bufnr = bufnr })
    vim.lsp.inlay_hint.enable(not enabled, { bufnr = bufnr })
end

return M
