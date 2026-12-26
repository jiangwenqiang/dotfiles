-- Async Telescope pickers for LSP symbols.
-- `document` pre-requests documentSymbol for the current buffer: 0 results
-- notify, 1 result jumps directly, and multiple results open Telescope
-- preloaded. `workspace` is an interactive, debounced picker for
-- workspace/symbol that stays open even for a single result.
-- Both use the same symbol row layout and lsp.cache.

local M = {}

local actions = require("telescope.actions")
local cache = require("lsp.cache")
local conf = require("telescope.config").values
local picker = require("lsp.picker")
local search = require("lsp.search")
local state = require("telescope.state")
local strings = require("plenary.strings")

local DEFAULT_DEBOUNCE_MS = 150
local MIN_PATH_WIDTH = 10

-- Symbol row layout. Uses content-sized columns so symbol names stay aligned
-- and nothing is clipped by the result window: name, type, then path when
-- space remains.

---@return integer
local function available_width()
  local status = state.get_status(vim.api.nvim_get_current_buf())
  if status and status.layout and status.layout.results and status.picker then
    local caret = status.picker.selection_caret or ""
    return math.max(
      20,
      vim.api.nvim_win_get_width(status.layout.results.winid)
        - vim.fn.strdisplaywidth(caret)
    )
  end
  return math.max(20, vim.o.columns - 12)
end

---@param item vim.quickfix.entry
---@return string, string
local function symbol_item_fields(item)
  local symbol = item.user_data
  local symbol_type = item.kind or "Unknown"
  local symbol_name
  local container
  if symbol and symbol.name then
    symbol_name = symbol.name
    container = symbol.containerName
  else
    local t, n = tostring(item.text or ""):match("%[(.+)%]%s+(.*)")
    symbol_type = t or symbol_type
    symbol_name = n or item.text or ""
  end
  if container and container ~= "" then
    symbol_name = symbol_name .. " in " .. container
  end
  return symbol_name, symbol_type
end

---@param show_path boolean
---@param stats { name: integer, type: integer }
---@return fun(entry: table): string
local function make_symbol_display(show_path, stats)
  return function(entry)
    local width = available_width()
    if width < 3 then
      return strings.truncate(entry.symbol_name, width)
    end

    local type_col = math.max(stats.type, 1)
    type_col = math.min(type_col, width - 2)
    local name_col = math.max(stats.name, 1)
    name_col = math.min(name_col, width - 1 - type_col)

    local parts = {
      strings.align_str(strings.truncate(entry.symbol_name, name_col), name_col),
      strings.align_str(
        strings.truncate(entry.symbol_type:lower(), type_col),
        type_col
      ),
    }

    if show_path and entry.display_path ~= "" then
      local path_col = width - name_col - 1 - type_col - 1
      if path_col >= MIN_PATH_WIDTH then
        parts[#parts + 1] = strings.align_str(
          strings.truncate(entry.display_path, path_col, "…", -1),
          path_col
        )
      end
    end

    return table.concat(parts, " ")
  end
end

---@param opts { show_path?: boolean }?
---@return fun(item: vim.quickfix.entry): table
local function symbol_entry_maker(opts)
  opts = opts or {}
  local show_path = opts.show_path ~= false
  local stats = { name = 0, type = 0 }
  local display = make_symbol_display(show_path, stats)

  return function(item)
    local symbol_name, symbol_type = symbol_item_fields(item)
    local name_width = vim.fn.strdisplaywidth(symbol_name)
    local type_width = vim.fn.strdisplaywidth(symbol_type:lower())
    if name_width > stats.name then
      stats.name = name_width
    end
    if type_width > stats.type then
      stats.type = type_width
    end

    local filename = item.filename
    local display_path = filename and vim.fn.fnamemodify(filename, ":.") or ""
    local ordinal = symbol_name .. " " .. symbol_type
    if show_path and filename then
      ordinal = filename .. " " .. ordinal
    end

    return {
      value = item,
      ordinal = ordinal,
      display = display,
      filename = filename,
      lnum = item.lnum,
      col = item.col,
      symbol_name = symbol_name,
      symbol_type = symbol_type,
      display_path = display_path,
    }
  end
end

-- Workspace symbols

---@param bufnr integer
---@return boolean
local function supports_workspace_symbols(bufnr)
  for _, client in ipairs(vim.lsp.get_clients({ bufnr = bufnr })) do
    if client:supports_method("workspace/symbol", bufnr) then
      return true
    end
  end
  return false
end

--- Find a buffer with a workspace-symbol client, preferring the current buffer.
--- Falling back to other buffers lets the picker work from Telescope prompts,
--- explorer sidebars, or non-Java buffers while a Java file is open elsewhere.
---@param current_bufnr integer
---@return integer?
local function resolve_bufnr(current_bufnr)
  if supports_workspace_symbols(current_bufnr) then
    return current_bufnr
  end
  local alternate = vim.fn.bufnr("#")
  if alternate ~= -1 and supports_workspace_symbols(alternate) then
    return alternate
  end
  local buffers = vim.fn.getbufinfo({ bufloaded = 1 })
  table.sort(buffers, function(a, b)
    if a.lastused ~= b.lastused then
      return a.lastused > b.lastused
    end
    return a.bufnr > b.bufnr
  end)
  for _, info in ipairs(buffers) do
    if info.bufnr ~= current_bufnr and supports_workspace_symbols(info.bufnr) then
      return info.bufnr
    end
  end
  return nil
end

---@class WorkspaceSymbolEntry
---@field filename string
---@field range lsp.Range
---@field symbol lsp.WorkspaceSymbol|lsp.SymbolInformation
---@field encoding 'utf-8'|'utf-16'|'utf-32'

---@param symbols (lsp.WorkspaceSymbol|lsp.SymbolInformation)[]
---@param encoding 'utf-8'|'utf-16'|'utf-32'
---@param out WorkspaceSymbolEntry[]
local function flatten_symbols(symbols, encoding, out)
  for _, symbol in ipairs(symbols) do
    local location = symbol.location
    if location and location.uri and location.range then
      out[#out + 1] = {
        filename = vim.uri.to_fname(location.uri),
        range = location.range,
        symbol = symbol,
        encoding = encoding,
      }
    end
    if symbol.children then
      flatten_symbols(symbol.children, encoding, out)
    end
  end
end

---@param entries WorkspaceSymbolEntry[]
---@return vim.quickfix.entry[]
local function workspace_entries_to_items(entries)
  local items = {}
  for _, entry in ipairs(entries) do
    local symbol = entry.symbol
    local range = entry.range
    local kind = vim.lsp.protocol.SymbolKind[symbol.kind] or "Unknown"
    local is_deprecated = symbol.deprecated == true
      or (
        symbol.tags ~= nil
        and vim.tbl_contains(symbol.tags, vim.lsp.protocol.SymbolTag.Deprecated)
      )
    local container = symbol.containerName
    local container_suffix = (container ~= nil and container ~= "") and (" in " .. container) or ""
    local text = string.format(
      "[%s] %s%s%s",
      kind,
      symbol.name,
      container_suffix,
      is_deprecated and " (deprecated)" or ""
    )

    -- Do not read the target files here to convert UTF-16 columns to byte
    -- offsets: workspace/symbol responses can span hundreds of files and
    -- synchronous reads block the UI on every keystroke. Java declaration
    -- prefixes are ASCII, so the character offset is the byte offset.
    items[#items + 1] = {
      filename = entry.filename,
      lnum = range.start.line + 1,
      col = range.start.character + 1,
      end_lnum = range["end"].line + 1,
      end_col = range["end"].character + 1,
      kind = kind,
      text = text,
      user_data = symbol,
    }
  end
  return items
end

---@param results table<integer, { err?: lsp.ResponseError?, error?: lsp.ResponseError?, result?: lsp.WorkspaceSymbol[] }>
---@return vim.quickfix.entry[], string[]
local function collect_workspace_items(results)
  local entries, errors = {}, {}
  for client_id, response in pairs(results) do
    local err = response.err or response.error
    if err then
      errors[#errors + 1] = "[workspace-symbols] " .. (err.message or "request failed")
    elseif response.result then
      local client = vim.lsp.get_client_by_id(client_id)
      if client then
        flatten_symbols(response.result, client.offset_encoding, entries)
      end
    end
  end
  return workspace_entries_to_items(entries), errors
end

---@param opts table?
function M.workspace(opts)
  opts = opts or {}
  local bufnr = resolve_bufnr(vim.api.nvim_get_current_buf())

  if not bufnr then
    local msg
    if #vim.lsp.get_clients() == 0 then
      msg = "[workspace-symbols] No LSP client is attached; open a source file first"
    else
      msg = "[workspace-symbols] Attached LSP clients do not support workspace symbols"
    end
    vim.notify(msg, vim.log.levels.WARN)
    return
  end

  picker.open(opts, {
    prompt_title = "LSP Workspace Symbols",
    search_label = function(prompt)
      local query = prompt:match("^%s*(.-)%s*$")
      if query == "" then
        return "workspace symbols"
      end
      return 'workspace symbols "' .. query .. '"'
    end,
    entry_maker = opts.entry_maker or symbol_entry_maker({ show_path = true }),
    reload_on_prompt = true,
    debounce_ms = opts.debounce or DEFAULT_DEBOUNCE_MS,
    close_on_empty = false,
    -- An empty query asks JDT LS for every symbol in the workspace, which is
    -- expensive enough to stall later searches. Wait until the user types.
    should_request = function(prompt)
      return not prompt:match("^%s*$")
    end,
    attach_mappings = function(_, map)
      map("i", "<c-space>", actions.to_fuzzy_refine)
      return true
    end,
    load = function(done, prompt)
      local function deliver(items, errors)
        for _, message in ipairs(errors) do
          vim.notify(message, vim.log.levels.ERROR)
        end
        done(items)
      end
      return cache.request({
        method = "workspace/symbol",
        bufnr = bufnr,
        key = prompt,
        start = function(result)
          return vim.lsp.buf_request_all(bufnr, "workspace/symbol", { query = prompt }, function(results)
            local items, errors = collect_workspace_items(results)
            result(items, errors)
          end)
        end,
      }, deliver)
    end,
  })
end

-- Document symbols

---@param results table<integer, { err?: lsp.ResponseError, error?: lsp.ResponseError, result?: lsp.DocumentSymbol[]|lsp.SymbolInformation[] }>
---@param bufnr integer
---@return vim.quickfix.entry[], string[]
local function collect_document_items(results, bufnr)
  local items, errors = {}, {}
  for client_id, response in pairs(results) do
    local err = response.err or response.error
    if err then
      errors[#errors + 1] = "textDocument/documentSymbol : " .. (err.message or vim.inspect(err))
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
  return items, errors
end

---@param opts table?
function M.document(opts)
  opts = opts or {}
  if not opts.entry_maker then
    opts = vim.tbl_extend("force", {}, opts, {
      entry_maker = symbol_entry_maker({ show_path = false }),
    })
  end

  local bufnr = vim.api.nvim_get_current_buf()
  local win = vim.api.nvim_get_current_win()
  local empty_message = "No results from textDocument/documentSymbol"

  local token = search.begin("document symbols")
  cache.request({
    method = "textDocument/documentSymbol",
    bufnr = bufnr,
    key = "buffer",
    start = function(result)
      local params = function(client)
        return vim.lsp.util.make_position_params(win, client.offset_encoding)
      end
      return vim.lsp.buf_request_all(bufnr, "textDocument/documentSymbol", params, function(results)
        local items, errors = collect_document_items(results, bufnr)
        result(items, errors)
      end)
    end,
  }, function(items, errors)
    search.finish(token)
    picker.present_preloaded(items, errors, opts, {
      prompt_title = "LSP Document Symbols",
      search_label = "document symbols",
      empty_message = empty_message,
      win = win,
      entry_maker = opts.entry_maker,
      sorter = conf.prefilter_sorter {
        tag = "symbol_type",
        sorter = conf.generic_sorter(opts),
      },
      push_cursor_on_edit = true,
      push_tagstack_on_edit = true,
    })
  end)
end

return M
