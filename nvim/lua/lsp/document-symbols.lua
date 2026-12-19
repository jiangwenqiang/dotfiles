-- Telescope picker for LSP document symbols, using the shared symbol layout.

local M = {}

---@param opts table?
function M.pick(opts)
  opts = opts or {}
  if not opts.entry_maker then
    opts = vim.tbl_extend("force", {}, opts, {
      entry_maker = require("lsp.symbol-layout").entry_maker({ show_path = false }),
    })
  end
  require("telescope.builtin").lsp_document_symbols(opts)
end

return M
