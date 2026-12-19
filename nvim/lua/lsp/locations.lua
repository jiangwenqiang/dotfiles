-- Async Telescope pickers for LSP location requests:
-- references, definitions and implementations.

local M = {}

local conf = require("telescope.config").values
local picker = require("lsp.picker")

---@param results table<integer, { err?: lsp.ResponseError, error?: lsp.ResponseError, result?: lsp.Location[] }>
---@param method string
---@return vim.quickfix.entry[]
local function collect_items(results, method)
  local items = {}
  for client_id, response in pairs(results) do
    local err = response.err or response.error
    if err then
      vim.notify(
        method .. " : " .. (err.message or vim.inspect(err)),
        vim.log.levels.ERROR
      )
    elseif response.result ~= nil then
      local client = vim.lsp.get_client_by_id(client_id)
      if client then
        local locations = response.result
        if not vim.islist(locations) then
          locations = { locations }
        end
        vim.list_extend(
          items,
          vim.lsp.util.locations_to_items(locations, client.offset_encoding)
        )
      end
    end
  end
  return items
end

---@param items vim.quickfix.entry[]
---@param opts table
---@return vim.quickfix.entry[]
local function filter_ignored(items, opts)
  local patterns = opts.file_ignore_patterns or conf.file_ignore_patterns
  if patterns and not vim.tbl_isempty(patterns) then
    items = vim.tbl_filter(function(item)
      for _, pattern in ipairs(patterns) do
        if item.filename and string.match(item.filename, pattern) then
          return false
        end
      end
      return true
    end, items)
  end
  return items
end

---@param method string
---@param title string
---@param opts table
---@param spec? { params?: table, filter?: fun(items: vim.quickfix.entry[], filepath: string, lnum: integer): vim.quickfix.entry[] }
local function pick(method, title, opts, spec)
  spec = spec or {}
  local bufnr = vim.api.nvim_get_current_buf()
  local win = vim.api.nvim_get_current_win()
  local filepath = vim.api.nvim_buf_get_name(bufnr)
  local lnum = vim.api.nvim_win_get_cursor(win)[1]

  local params = function(client)
    local request_params = vim.lsp.util.make_position_params(win, client.offset_encoding)
    if spec.params then
      request_params = vim.tbl_extend("force", request_params, spec.params)
    end
    return request_params
  end

  picker.open(opts, {
    prompt_title = title,
    empty_message = "No " .. title .. " found",
    load = function(done)
      return vim.lsp.buf_request_all(bufnr, method, params, function(results)
        local items = collect_items(results, method)
        if spec.filter then
          items = spec.filter(items, filepath, lnum)
        end
        done(filter_ignored(items, opts))
      end)
    end,
  })
end

---@param opts table?
function M.references(opts)
  opts = opts or {}
  return pick("textDocument/references", "LSP References", opts, {
    params = { context = { includeDeclaration = true } },
    filter = function(items, filepath, lnum)
      if opts.include_current_line then
        return items
      end
      return vim.tbl_filter(function(item)
        return not (item.filename == filepath and item.lnum == lnum)
      end, items)
    end,
  })
end

---@param opts table?
function M.definitions(opts)
  return pick("textDocument/definition", "LSP Definitions", opts or {})
end

---@param opts table?
function M.implementations(opts)
  return pick("textDocument/implementation", "LSP Implementations", opts or {})
end

return M
