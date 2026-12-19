-- Shared Telescope entry maker for LSP document and workspace symbols.
-- Uses content-sized columns so symbol names stay aligned and nothing is
-- clipped by the result window: name, type, then path when space remains.

local M = {}

local state = require("telescope.state")
local strings = require("plenary.strings")

local MIN_PATH_WIDTH = 10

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
local function item_fields(item)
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
local function make_display(show_path, stats)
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
function M.entry_maker(opts)
  opts = opts or {}
  local show_path = opts.show_path ~= false
  local stats = { name = 0, type = 0 }
  local display = make_display(show_path, stats)

  return function(item)
    local symbol_name, symbol_type = item_fields(item)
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

return M
