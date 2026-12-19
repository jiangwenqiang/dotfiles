-- Async Telescope picker for LSP document symbols, using the shared symbol layout.

local M = {}

local conf = require("telescope.config").values
local picker = require("lsp.picker")
local symbol_layout = require("lsp.symbol-layout")

---@param results table<integer, { err?: lsp.ResponseError, error?: lsp.ResponseError, result?: lsp.DocumentSymbol[]|lsp.SymbolInformation[] }>
---@param bufnr integer
---@return vim.quickfix.entry[]
local function collect_items(results, bufnr)
  local items = {}
  for client_id, response in pairs(results) do
    local err = response.err or response.error
    if err then
      vim.notify(
        "textDocument/documentSymbol : " .. (err.message or vim.inspect(err)),
        vim.log.levels.ERROR
      )
    elseif response.result ~= nil then
      local client = vim.lsp.get_client_by_id(client_id)
      if client then
        local converted = vim.lsp.util.symbols_to_items(
          response.result,
          bufnr,
          client.offset_encoding
        )
        if converted then
          vim.list_extend(items, converted)
        end
      end
    end
  end
  table.sort(items, function(a, b)
    return a.lnum < b.lnum
  end)
  return items
end

---@param opts table?
function M.pick(opts)
  opts = opts or {}
  if not opts.entry_maker then
    opts = vim.tbl_extend("force", {}, opts, {
      entry_maker = symbol_layout.entry_maker({ show_path = false }),
    })
  end

  local bufnr = vim.api.nvim_get_current_buf()
  local win = vim.api.nvim_get_current_win()
  local params = function(client)
    return vim.lsp.util.make_position_params(win, client.offset_encoding)
  end

  picker.open(opts, {
    prompt_title = "LSP Document Symbols",
    entry_maker = opts.entry_maker,
    sorter = conf.prefilter_sorter {
      tag = "symbol_type",
      sorter = conf.generic_sorter(opts),
    },
    empty_message = "No results from textDocument/documentSymbol",
    push_cursor_on_edit = true,
    push_tagstack_on_edit = true,
    load = function(done)
      return vim.lsp.buf_request_all(
        bufnr,
        "textDocument/documentSymbol",
        params,
        function(results)
          done(collect_items(results, bufnr))
        end
      )
    end,
  })
end

return M
