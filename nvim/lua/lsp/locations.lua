-- Async Telescope pickers for LSP location requests:
-- references, definitions and implementations, backed by lsp.cache.
-- All three pre-request before opening Telescope: 0 results notify, 1 result
-- jumps directly, and multiple results open Telescope preloaded.

local M = {}

local cache = require("lsp.cache")
local conf = require("telescope.config").values
local picker = require("lsp.picker")
local search = require("lsp.search")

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
---@param label string
---@param opts table
---@param spec? { cache?: { params?: table }, filter?: fun(items: vim.quickfix.entry[], filepath: string, lnum: integer): vim.quickfix.entry[] }
local function pick(method, title, label, opts, spec)
  spec = spec or {}
  opts = opts or {}
  local bufnr = vim.api.nvim_get_current_buf()
  local win = vim.api.nvim_get_current_win()
  local filepath = vim.api.nvim_buf_get_name(bufnr)
  local cursor = vim.api.nvim_win_get_cursor(win)
  local lnum, col = cursor[1], cursor[2]
  local empty_message = "No " .. title .. " found"

  local function postprocess(items)
    items = vim.list_slice(items)
    if spec.filter then
      items = spec.filter(items, filepath, lnum)
    end
    return filter_ignored(items, opts)
  end

  local word = vim.fn.expand("<cword>")
  if word ~= "" then
    label = label .. " for " .. word
  end
  local token = search.begin(label)
  cache.request_position(method, { bufnr = bufnr, win = win, lnum = lnum, col = col }, spec.cache, function(items, errors)
    search.finish(token)
    picker.present_preloaded(items, errors, opts, {
      prompt_title = title,
      search_label = label,
      empty_message = empty_message,
      win = win,
      filter = postprocess,
    })
  end)
end

---@param opts table?
function M.references(opts)
  opts = opts or {}
  return pick("textDocument/references", "LSP References", "references", opts, {
    cache = { params = { context = cfg.lsp.references_context } },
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
  return pick("textDocument/definition", "LSP Definitions", "definitions", opts or {}, {})
end

---@param opts table?
function M.declarations(opts)
  return pick("textDocument/declaration", "LSP Declarations", "declarations", opts or {}, {})
end

---@param opts table?
function M.type_definitions(opts)
  return pick("textDocument/typeDefinition", "LSP Type Definitions", "type definitions", opts or {}, {})
end

---@param opts table?
function M.implementations(opts)
  return pick("textDocument/implementation", "LSP Implementations", "implementations", opts or {}, {})
end

return M
