-- Shared searching indicator for LSP searches.
-- Usage: local token = M.begin(label); ... M.finish(token). The message is
-- shown only after DELAY_MS so fast cached results do not flash the command
-- line. Concurrent searches show the latest one; finishing it restores the
-- previous active label, and finishing the last search clears the message.

local M = {}

local DELAY_MS = 200
local PREFIX = "LSP: searching "
local SUFFIX = "..."
local DEFAULT_LABEL = "results"
-- messages.lua auto-clears visible messages after 3s by default. A long
-- timeout keeps our indicator alive until M.finish updates or clears it.
local PERSISTENT_TIMEOUT_MS = 3600000

local active = {}
local timer = nil
local shown = false
local shown_message = nil
local generation = 0

local function trim(value)
  return (value:gsub("^%s+", ""):gsub("%s+$", ""))
end

---@param label string?
---@return string
local function clean_label(label)
  label = tostring(label or DEFAULT_LABEL):gsub("%s+", " ")
  label = trim(label)
  if label == "" then
    return DEFAULT_LABEL
  end
  return label
end

---@param label string?
---@return string
local function message_for(label)
  label = clean_label(label)
  local max_width = math.max(1, vim.o.columns - 1)
  local available = max_width
    - vim.fn.strdisplaywidth(PREFIX)
    - vim.fn.strdisplaywidth(SUFFIX)
  if available < 1 then
    return PREFIX .. SUFFIX
  end
  if vim.fn.strdisplaywidth(label) > available then
    local truncated = ""
    local width = 0
    for index = 1, vim.fn.strchars(label) do
      local char = vim.fn.strcharpart(label, index - 1, 1)
      local char_width = vim.fn.strdisplaywidth(char)
      if width + char_width > available then
        break
      end
      truncated = truncated .. char
      width = width + char_width
    end
    label = truncated
  end
  return PREFIX .. label .. SUFFIX
end

local function visible_command_line()
  if #vim.api.nvim_list_uis() == 0 or vim.o.cmdheight < 1 then
    return nil
  end
  local chars = {}
  for col = 1, vim.o.columns do
    chars[#chars + 1] = vim.fn.screenstring(vim.o.lines, col)
  end
  return (table.concat(chars):gsub("%s+$", ""))
end

local function matches_visible(visible, expected)
  visible = trim(visible)
  expected = trim(expected)
  if visible == expected then
    return true
  end
  return vim.fn.strdisplaywidth(visible) >= vim.o.columns
    and vim.startswith(expected, visible)
end

local function current_message()
  local latest = active[#active]
  if not latest then
    return nil
  end
  return message_for(latest.label)
end

---@param message string
local function display(message)
  if shown and shown_message == message then
    return
  end
  shown = true
  shown_message = message
  vim.notify(message, vim.log.levels.INFO, { timeout = PERSISTENT_TIMEOUT_MS })
end

local function hide()
  if not shown then
    return
  end
  local message = shown_message
  shown = false
  shown_message = nil
  if not message then
    return
  end
  local visible = visible_command_line()
  if visible and matches_visible(visible, message) then
    vim.api.nvim_echo({ { "" } }, false, {})
  end
end

local function cancel_timer()
  local t = timer
  timer = nil
  if t then
    pcall(function()
      t:stop()
    end)
    pcall(function()
      t:close()
    end)
  end
end

local function arm()
  if timer or shown then
    return
  end
  local gen = generation
  local t = vim.uv.new_timer()
  timer = t
  t:start(
    DELAY_MS,
    0,
    vim.schedule_wrap(function()
      if timer == t then
        timer = nil
      end
      pcall(function()
        t:stop()
        t:close()
      end)
      if gen ~= generation or #active == 0 then
        return
      end
      local message = current_message()
      if message then
        display(message)
      end
    end)
  )
end

---@param label? string
---@return table token
function M.begin(label)
  local token = { label = clean_label(label) }
  active[#active + 1] = token
  if shown then
    local message = current_message()
    if message then
      display(message)
    end
  else
    arm()
  end
  return token
end

---@param token table?
function M.finish(token)
  if not token then
    return
  end
  local index
  for i, active_token in ipairs(active) do
    if active_token == token then
      index = i
      break
    end
  end
  if not index then
    return
  end
  table.remove(active, index)
  if #active == 0 then
    generation = generation + 1
    cancel_timer()
    hide()
    return
  end
  if shown then
    local message = current_message()
    if message then
      display(message)
    end
  end
end

return M
