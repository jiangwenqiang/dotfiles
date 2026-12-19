-- Async Telescope picker for LSP workspace symbols
-- Debounces queries, cancels in-flight requests, and ignores stale responses.

local M = {}

local pickers = require("telescope.pickers")
local conf = require("telescope.config").values
local actions = require("telescope.actions")
local symbol_layout = require("lsp.symbol-layout")

local DEFAULT_DEBOUNCE_MS = 150
local NOTIFY_TIMEOUT_MS = 3000

local notify_timer
local notify_generation = 0

---Show a message that clears itself after a short delay.
---Default `vim.notify` writes to the command line and leaves the message there
---until another message arrives; this config has no notification plugin.
---@param msg string
---@param level integer
local function transient_notify(msg, level)
  vim.notify(msg, level, { timeout = NOTIFY_TIMEOUT_MS })
  notify_generation = notify_generation + 1
  local this_generation = notify_generation
  if notify_timer and not notify_timer:is_closing() then
    notify_timer:stop()
    notify_timer:close()
  end
  notify_timer = vim.defer_fn(function()
    notify_timer = nil
    if this_generation ~= notify_generation then
      return
    end
    local last = vim.fn.execute("messages"):match("([^\n]*)\n?$")
    if last == msg then
      vim.api.nvim_echo({ { "" } }, false, {})
    end
  end, NOTIFY_TIMEOUT_MS)
end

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
local function entries_to_items(entries)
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
---@return vim.quickfix.entry[]
local function collect_items(results)
  local entries = {}
  for client_id, response in pairs(results) do
    local err = response.err or response.error
    if err then
      transient_notify(
        "[workspace-symbols] " .. (err.message or "request failed"),
        vim.log.levels.ERROR
      )
    elseif response.result then
      local client = vim.lsp.get_client_by_id(client_id)
      if client then
        flatten_symbols(response.result, client.offset_encoding, entries)
      end
    end
  end
  return entries_to_items(entries)
end

---@param opts table?
function M.pick(opts)
  opts = opts or {}
  local bufnr = resolve_bufnr(vim.api.nvim_get_current_buf())

  if not bufnr then
    local msg
    if #vim.lsp.get_clients() == 0 then
      msg = "[workspace-symbols] No LSP client is attached; open a source file first"
    else
      msg = "[workspace-symbols] Attached LSP clients do not support workspace symbols"
    end
    transient_notify(msg, vim.log.levels.WARN)
    return
  end

  local debounce_ms = opts.debounce or DEFAULT_DEBOUNCE_MS
  local timer = vim.uv.new_timer()
  local cancel_request = function() end
  local generation = 0

  local function stop_timer()
    if timer and not timer:is_closing() then
      timer:stop()
    end
  end

  local finder = setmetatable({
    close = function()
      generation = generation + 1
      stop_timer()
      if timer and not timer:is_closing() then
        timer:close()
      end
      timer = nil
      cancel_request()
      cancel_request = function() end
    end,
  }, {
    __call = function(_, prompt, process_result, process_complete)
      stop_timer()
      cancel_request()
      generation = generation + 1
      local this_generation = generation

      local function request()
        if this_generation ~= generation then
          return
        end
        -- An empty query asks JDT LS for every symbol in the workspace, which is
        -- expensive enough to stall later searches. Wait until the user types.
        if prompt:match("^%s*$") then
          process_complete()
          return
        end
        cancel_request = vim.lsp.buf_request_all(
          bufnr,
          "workspace/symbol",
          { query = prompt },
          function(results)
            if this_generation ~= generation then
              return
            end
            local entry_maker = opts.entry_maker
              or symbol_layout.entry_maker({ show_path = true })
            local entries = {}
            for _, item in ipairs(collect_items(results)) do
              local entry = entry_maker(item)
              if entry then
                entries[#entries + 1] = entry
              end
            end
            local index = 0
            for _, entry in ipairs(entries) do
              index = index + 1
              entry.index = index
              if process_result(entry) then
                break
              end
            end
            process_complete()
          end
        )
      end

      if not timer then
        return
      end

      if debounce_ms > 0 then
        timer:start(debounce_ms, 0, vim.schedule_wrap(request))
      else
        vim.schedule(request)
      end
    end,
  })

  pickers
    .new(opts, {
      prompt_title = "LSP Workspace Symbols",
      finder = finder,
      previewer = conf.qflist_previewer(opts),
      sorter = conf.generic_sorter(opts),
      attach_mappings = function(_, map)
        map("i", "<c-space>", actions.to_fuzzy_refine)
        return true
      end,
    })
    :find()
end

return M
