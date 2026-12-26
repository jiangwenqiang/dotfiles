-- JDTLS cursor placement for Java buffers.
-- Puts the cursor on the Java type declaration when a file opens at line 1
-- (for example from a file picker). Owned by the JDTLS provider instead of
-- the core autocmd framework.

local M = {}

local JAVA_TYPE_KEYWORDS = { "class", "interface", "enum", "record" }

--- Remove comments and string/char literals so type declarations mentioned
--- inside them are not mistaken for the file's real declaration.
---@param line string
---@param in_block_comment boolean
---@return string, boolean
local function strip_java_noise(line, in_block_comment)
  local out = {}
  local i = 1
  local len = #line
  while i <= len do
    if in_block_comment then
      local close = line:find("*/", i, true)
      if not close then
        return table.concat(out), true
      end
      in_block_comment = false
      i = close + 2
    else
      local c = line:sub(i, i)
      local next_c = line:sub(i + 1, i + 1)
      if c == "/" and next_c == "/" then
        break
      elseif c == "/" and next_c == "*" then
        in_block_comment = true
        i = i + 2
      elseif c == '"' or c == "'" then
        local quote = c
        i = i + 1
        while i <= len do
          local ch = line:sub(i, i)
          if ch == "\\" then
            i = i + 2
          elseif ch == quote then
            i = i + 1
            break
          else
            i = i + 1
          end
        end
        out[#out + 1] = " "
      else
        out[#out + 1] = c
        i = i + 1
      end
    end
  end
  return table.concat(out), in_block_comment
end

---@param line string
---@return integer?, string?
local function find_java_type_name(line)
  local best_col, best_name
  for _, keyword in ipairs(JAVA_TYPE_KEYWORDS) do
    local _, end_col, name = line:find("%f[%w_]" .. keyword .. "%s+([^%s%(%{<]+)")
    if name then
      -- Cursor columns are 0-based byte offsets; `end_col` is 1-based.
      local col = end_col - #name
      if not best_col or col < best_col then
        best_col, best_name = col, name
      end
    end
  end
  return best_col, best_name
end

---@param bufnr integer
---@return { [1]: integer, [2]: integer }?
local function find_java_type_position(bufnr)
  local basename = vim.fn.fnamemodify(vim.api.nvim_buf_get_name(bufnr), ":t:r")
  local lines = vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)
  local first
  local in_block_comment = false
  for lnum, raw_line in ipairs(lines) do
    local line
    line, in_block_comment = strip_java_noise(raw_line, in_block_comment)
    local col, name = find_java_type_name(line)
    if col then
      if name == basename then
        return { lnum, col }
      end
      first = first or { lnum, col }
    end
  end
  return first
end

-- Windows whose BufEnter just re-entered a lir directory buffer. lir re-runs
-- its init there and queues `normal! 0` with vim.schedule(); if Telescope
-- immediately edits a file in that window, the queued command runs against the
-- new buffer and resets its column to 0.
local pending_lir_reset = {}

local function mark_lir_bufenter()
  if vim.bo.filetype ~= "lir" then
    return
  end
  local win = vim.api.nvim_get_current_win()
  local seq = (pending_lir_reset[win] or 0) + 1
  pending_lir_reset[win] = seq
  vim.schedule(function()
    if pending_lir_reset[win] == seq then
      pending_lir_reset[win] = nil
    end
  end)
end

--- A deferred cursor reset (lir's queued `normal! 0`, or Neovim's post-read
--- adjustment when the declaration is on line 1) can run after the buffer
--- cursor placement. Re-apply only if the cursor is still on the declaration
--- line at column 0, leaving explicit jump targets alone.
---@param win integer
---@param bufnr integer
---@param pos { [1]: integer, [2]: integer }
local function schedule_type_cursor_restore(win, bufnr, pos)
  vim.schedule(function()
    if not vim.api.nvim_win_is_valid(win) or vim.api.nvim_win_get_buf(win) ~= bufnr then
      return
    end
    local after = vim.api.nvim_win_get_cursor(win)
    if after[1] == pos[1] and after[2] == 0 then
      vim.api.nvim_win_set_cursor(win, pos)
    end
  end)
end

--- Put the cursor on the Java type name when a file opens at line 1 (for
--- example from a file picker). Explicit line jumps and restored sessions have
--- a non-default cursor position and are left alone.
---@param args vim.api.keyset.create_autocmd.callback_args
local function place_cursor_on_java_type(args)
  if vim.api.nvim_get_current_buf() ~= args.buf then
    return
  end
  local win = vim.api.nvim_get_current_win()
  local cursor = vim.api.nvim_win_get_cursor(win)
  if cursor[1] ~= 1 or cursor[2] ~= 0 then
    return
  end
  local pos = find_java_type_position(args.buf)
  if pos then
    vim.api.nvim_win_set_cursor(win, pos)
    if pending_lir_reset[win] or pos[1] == 1 then
      schedule_type_cursor_restore(win, args.buf, pos)
    end
  end
end

--- NvimTree moves an already-loaded Java buffer into the window lir was using
--- (`view._prevent_buffer_override`). Switching to that window re-enters the
--- lir buffer and queues its `normal! 0`, while `:edit` on the loaded buffer
--- fires BufEnter but not BufReadPost. The queued reset then runs after
--- Neovim restored the saved cursor and leaves it at column 0 of the type
--- line. Schedule the same re-check so the type name stays selected.
---@param args vim.api.keyset.create_autocmd.callback_args
local function place_cursor_after_lir_transition(args)
  local win = vim.api.nvim_get_current_win()
  if not pending_lir_reset[win] then
    return
  end
  if vim.api.nvim_get_current_buf() ~= args.buf then
    return
  end
  local pos = find_java_type_position(args.buf)
  if not pos then
    return
  end
  local cursor = vim.api.nvim_win_get_cursor(win)
  if cursor[1] == 1 and cursor[2] == 0 then
    vim.api.nvim_win_set_cursor(win, pos)
    schedule_type_cursor_restore(win, args.buf, pos)
  elseif cursor[1] == pos[1] and cursor[2] == pos[2] then
    schedule_type_cursor_restore(win, args.buf, pos)
  end
end

--- Register the Java-file cursor autocmd.
--- Called when the JDTLS provider is resolved, before buffers are read:
--- `on_attach` runs too late to catch the first Java file's `BufReadPost`.
function M.setup()
  local group = vim.api.nvim_create_augroup("jdtls_type_cursor", { clear = true })
  vim.api.nvim_create_autocmd("BufEnter", {
    group = group,
    callback = mark_lir_bufenter,
  })
  vim.api.nvim_create_autocmd("BufReadPost", {
    group = group,
    pattern = "*.java",
    desc = "Place cursor on the Java type name when opening at line 1",
    callback = place_cursor_on_java_type,
  })
  vim.api.nvim_create_autocmd("BufEnter", {
    group = group,
    pattern = "*.java",
    desc = "Re-apply the Java type cursor after a lir window transition",
    callback = place_cursor_after_lir_transition,
  })
end

return M
